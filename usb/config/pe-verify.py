#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Authenticode PE signature verifier for the Secure Boot signed
# shim / GRUB binaries (build-host tool, not shipped in the image).
#
# Replaces a name-only check (openssl pkcs7 -print_certs text grep),
# which accepted (a) a signature transplanted from another binary
# onto an unsigned/modified PE and (b) a self-signed certificate
# merely *named* like a Microsoft/Canonical signer. This verifier,
# for every WIN_CERTIFICATE entry in the PE Security directory
# (dualsigned binaries carry two, Canonical first):
#   1. recomputes the Authenticode hash of the PE image (excluding
#      the PE checksum field, the Security directory entry and the
#      certificate table itself) and requires it to equal the
#      digest in the PKCS#7 SpcIndirectDataContent;
#   2. requires the messageDigest signed attribute to equal the
#      hash of the content, and the signed attributes' signature
#      to verify with the signer certificate's public key
#      (openssl dgst -verify);
#   3. requires the expected signer chain:
#      - microsoft: leaf Subject is a Microsoft UEFI signer, the
#        issuing "Microsoft Corporation UEFI CA 2011" certificate
#        is present in the blob, its SHA-256 fingerprint matches
#        the pinned anchor below, and the leaf signature verifies
#        under it at the signing time (openssl verify -attime);
#      - canonical: leaf Subject is Canonical Secure Boot Signing,
#        Issuer is the Canonical Master Certificate Authority, the
#        leaf is not self-signed, its fingerprint matches the
#        pinned anchor below (the Master CA certificate itself is
#        not in the blob; it lives in firmware trust stores and in
#        Ubuntu's shim lock-down, so the leaf fingerprint is the
#        anchor available here), and the signing time lies within
#        the leaf validity window.
# Any one entry passing all of the above is enough (dualsigned).
# The pinned fingerprints below are constants in this reviewed
# source file and are deliberately NOT overridable through the
# environment: an environment variable inherited by build.sh or
# verify.sh (e.g. a stale CI setting) must never be able to turn a
# self-signed forgery into a pass. A signer rotation is made by
# editing the pinned constants in a source change that reviewers
# can see, never by setting MS_UEFI_CA2011_SHA256 /
# CANONICAL_LEAF_SHA256.
# Usage: pe-verify.py microsoft|canonical <pe-file>
# Exit 0 iff at least one signature entry passes. Diagnostics on
# stdout (one line per entry) so callers can show them verbatim.
import hashlib
import os
import struct
import subprocess
import sys
import tempfile
import time

# Pinned anchors (see the header comment): constants only, never
# read from the environment.
MS_CA2011_FP = "48e99b991f57fc52f76149599bff0a58c47154229b9f8d603ac40d3500248507"
CANONICAL_LEAF_FP = "996bccf3fcf8c289dc534d412d3f3de7c79af2f1a8fab8c2fb0d94ab4a237977"

DIGEST_OIDS = {
    "1.3.14.3.2.26": "sha1",
    "2.16.840.1.101.3.4.2.4": "sha224",
    "2.16.840.1.101.3.4.2.1": "sha256",
    "2.16.840.1.101.3.4.2.2": "sha384",
    "2.16.840.1.101.3.4.2.3": "sha512",
    "1.2.840.113549.2.5": "md5",
}
OID_SIGNED_DATA = "1.2.840.113549.1.7.2"
OID_SPC_INDIRECT = "1.3.6.1.4.1.311.2.1.4"
OID_MESSAGE_DIGEST = "1.2.840.113549.1.9.4"
OID_SIGNING_TIME = "1.2.840.113549.1.9.5"


class DerError(Exception):
    pass


class Node:
    __slots__ = ("cls", "constructed", "tag", "content", "raw", "children", "hdr")

    def __init__(self, cls, constructed, tag, content, raw, hdr):
        self.cls = cls
        self.constructed = constructed
        self.tag = tag
        self.content = content
        self.raw = raw
        self.hdr = hdr
        self.children = []

    def kids(self):
        if not self.children and self.constructed:
            self.children = parse_all(self.content)
        return self.children


def parse_one(data, off=0):
    if off >= len(data):
        raise DerError("truncated DER")
    start = off
    b0 = data[off]
    off += 1
    cls = b0 >> 6
    constructed = bool(b0 & 0x20)
    tag = b0 & 0x1F
    if tag == 0x1F:
        tag = 0
        while True:
            if off >= len(data):
                raise DerError("truncated DER tag")
            b = data[off]
            off += 1
            tag = (tag << 7) | (b & 0x7F)
            if not b & 0x80:
                break
    if off >= len(data):
        raise DerError("truncated DER length")
    lb = data[off]
    off += 1
    if lb & 0x80:
        n = lb & 0x7F
        if n == 0 or off + n > len(data):
            raise DerError("bad DER length")
        length = int.from_bytes(data[off:off + n], "big")
        off += n
    else:
        length = lb
    if off + length > len(data):
        raise DerError("DER content overruns buffer")
    content = data[off:off + length]
    return Node(cls, constructed, tag, content, data[start:off + length], off - start), off + length


def parse_all(data):
    out = []
    off = 0
    while off < len(data):
        node, off = parse_one(data, off)
        out.append(node)
    return out


def oid_str(content):
    if not content:
        raise DerError("empty OID")
    parts = [content[0] // 40, content[0] % 40]
    val = 0
    for b in content[1:]:
        val = (val << 7) | (b & 0x7F)
        if not b & 0x80:
            parts.append(val)
            val = 0
    return ".".join(str(p) for p in parts)


def parse_time(node):
    s = node.content.decode("ascii", "replace").rstrip("Z")
    s = s.split(".")[0].split("+")[0].split("-")[0]
    if node.tag == 23:  # UTCTime YYMMDDHHMMSS
        yy = int(s[0:2])
        year = 2000 + yy if yy < 50 else 1900 + yy
        rest = s[2:]
    else:  # GeneralizedTime YYYYMMDDHHMMSS
        year = int(s[0:4])
        rest = s[4:]
    import calendar
    fields = [int(rest[i:i + 2]) for i in range(0, 10, 2)]
    while len(fields) < 5:
        fields.append(0)
    return calendar.timegm((year, fields[0], fields[1], fields[2], fields[3], fields[4], 0, 0, 0))


def pe_security(data):
    """Return (entries, cert_off, cert_size, checksum_off, sec_entry_off)."""
    if data[:2] != b"MZ":
        raise DerError("not a PE (no MZ)")
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        raise DerError("not a PE (no PE signature)")
    opt = pe + 24
    magic = struct.unpack_from("<H", data, opt)[0]
    dd_base = opt + (112 if magic == 0x20B else 96)
    sec_entry_off = dd_base + 4 * 8
    cert_off, cert_size = struct.unpack_from("<II", data, sec_entry_off)
    checksum_off = opt + 64
    entries = []
    if cert_size >= 8 and 0 < cert_off < len(data):
        p = cert_off
        end = min(cert_off + cert_size, len(data))
        while p + 8 <= end:
            wlen = struct.unpack_from("<I", data, p)[0]
            if wlen < 8 or p + wlen > end:
                break
            entries.append(data[p + 8:p + wlen])
            p += (wlen + 7) & ~7
    return entries, cert_off, cert_size, checksum_off, sec_entry_off


def authenticode_digest(data, algo, cert_off, cert_size, checksum_off, sec_entry_off):
    h = hashlib.new(algo)
    h.update(data[:checksum_off])
    h.update(data[checksum_off + 4:sec_entry_off])
    h.update(data[sec_entry_off + 8:cert_off])
    hashed = cert_off - 12  # bytes hashed so far (two skipped fields)
    rest = len(data) - cert_size - hashed
    if rest > 0:
        h.update(data[cert_off + cert_size:cert_off + cert_size + rest])
    total = len(data) - cert_size
    if total % 8:
        h.update(b"\0" * (8 - total % 8))
    return h.digest()


def parse_cert(der):
    top = parse_one(der)[0]
    tbs = top.kids()[0]
    kids = tbs.kids()
    i = 1 if kids and kids[0].cls == 2 else 0  # optional [0] version
    serial = int.from_bytes(kids[i].content, "big")
    issuer = kids[i + 2]
    validity = kids[i + 3].kids()
    subject = kids[i + 4]
    return {
        "der": der,
        "serial": serial,
        "issuer_raw": issuer.raw,
        "subject_raw": subject.raw,
        "not_before": parse_time(validity[0]),
        "not_after": parse_time(validity[1]),
        "fp": hashlib.sha256(der).hexdigest(),
    }


def run_openssl(args, inp=None):
    return subprocess.run(["openssl"] + args, input=inp,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def cert_names(der, td, tag):
    p = os.path.join(td, tag + ".der")
    with open(p, "wb") as f:
        f.write(der)
    r = run_openssl(["x509", "-inform", "DER", "-in", p, "-noout",
                     "-subject", "-issuer", "-serial"])
    out = r.stdout.decode("utf-8", "replace")
    names = {}
    for line in out.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            names[k.strip().lower()] = v.strip()
    return names, p


def verify_entry(mode, data, der, cert_off, cert_size, checksum_off, sec_entry_off):
    """Return (ok, reason)."""
    try:
        top = parse_one(der)[0]
        ci = top.kids()
        if oid_str(ci[0].content) != OID_SIGNED_DATA:
            return False, "not a PKCS#7 SignedData"
        signed_data = ci[1].kids()[0]
        sd = signed_data.kids()
        # ContentInfo is sd[2]; optional certs [0] follow it.
        content_info = sd[2]
        if oid_str(content_info.kids()[0].content) != OID_SPC_INDIRECT:
            return False, "content is not Authenticode SpcIndirectData"
        # The [0] explicit value holds the SpcIndirectDataContent,
        # either directly as a SEQUENCE or wrapped in an OCTET
        # STRING. Parse the SEQUENCE either way; the
        # messageDigest signed attribute is computed over the
        # encap node's content bytes in both forms.
        encap = content_info.kids()[1].kids()[0]
        econtent = encap.content
        indirect_seq = encap if encap.tag == 16 else parse_one(encap.content)[0]
        indirect = indirect_seq.kids()
        digest_info = indirect[1].kids()
        algo_oid = oid_str(digest_info[0].kids()[0].content)
        algo = DIGEST_OIDS.get(algo_oid)
        if not algo or algo == "md5":
            return False, f"unsupported Authenticode digest {algo_oid}"
        expected = digest_info[1].content
        computed = authenticode_digest(data, algo, cert_off, cert_size,
                                       checksum_off, sec_entry_off)
        if computed != expected:
            return False, "Authenticode digest mismatch (signature does not cover this binary)"
        cert_nodes = []
        signer_infos = None
        for extra in sd[3:]:
            if extra.cls == 2 and extra.tag == 0:
                cert_nodes = parse_all(extra.content)
            elif extra.cls == 0 and extra.tag == 17:  # SET OF SignerInfo
                signer_infos = extra.kids()
        if not cert_nodes:
            return False, "PKCS#7 carries no certificates"
        if not signer_infos:
            return False, "PKCS#7 carries no signer"
        certs = [parse_cert(c.raw) for c in cert_nodes]
        si = signer_infos[0].kids()
        ias = si[1].kids()
        signer_issuer_raw = ias[0].raw
        signer_serial = int.from_bytes(ias[1].content, "big")
        digest_algo = DIGEST_OIDS.get(oid_str(si[2].kids()[0].content))
        if not digest_algo:
            return False, "unsupported signer digest algorithm"
        idx = 3
        attrs = []
        signing_time = None
        message_digest = None
        if si[idx].cls == 2 and si[idx].tag == 0:  # [0] signedAttrs
            attr_node = si[idx]
            for a in attr_node.kids():
                ak = a.kids()
                aoid = oid_str(ak[0].content)
                vals = ak[1].kids() if len(ak) > 1 else []
                if aoid == OID_MESSAGE_DIGEST and vals:
                    message_digest = vals[0].content
                elif aoid == OID_SIGNING_TIME and vals:
                    signing_time = parse_time(vals[0])
            # SET OF encoding for signature verification: the [0]
            # tag is the single byte 0xa0; replacing it with the
            # SET tag 0x31 and keeping length+content gives the
            # encoding the signer actually signed.
            signed_attrs_der = b"\x31" + attr_node.raw[1:]
            idx += 1
        else:
            return False, "signer has no signed attributes"
        if message_digest is None:
            return False, "no messageDigest signed attribute"
        if hashlib.new(digest_algo, econtent).digest() != message_digest:
            return False, "messageDigest does not cover the content"
        signature = si[idx + 1].content
        leaf = next((c for c in certs if c["issuer_raw"] == signer_issuer_raw
                     and c["serial"] == signer_serial), None)
        if leaf is None:
            return False, "signer certificate not found in PKCS#7"
        if signing_time is None:
            signing_time = leaf["not_before"]
        with tempfile.TemporaryDirectory() as td:
            names, leaf_path = cert_names(leaf["der"], td, "leaf")
            subject = names.get("subject", "")
            issuer_s = names.get("issuer", "")
            pub = run_openssl(["x509", "-inform", "DER", "-in", leaf_path,
                               "-pubkey", "-noout"])
            if pub.returncode != 0:
                return False, "cannot read signer public key"
            pubp = os.path.join(td, "pub.pem")
            open(pubp, "wb").write(pub.stdout)
            sigp = os.path.join(td, "sig.bin")
            open(sigp, "wb").write(signature)
            attrp = os.path.join(td, "attrs.der")
            open(attrp, "wb").write(signed_attrs_der)
            vr = run_openssl(["dgst", "-" + digest_algo, "-verify", pubp,
                              "-signature", sigp, attrp])
            if vr.returncode != 0:
                return False, "signed-attributes signature does not verify"
            if leaf["issuer_raw"] == leaf["subject_raw"]:
                return False, "signer certificate is self-signed"
            if mode == "microsoft":
                if "Microsoft" not in subject or "UEFI" not in subject:
                    return False, f"leaf subject is not a Microsoft UEFI signer: {subject}"
                inter = next((c for c in certs
                              if c["subject_raw"] == leaf["issuer_raw"]), None)
                if inter is None:
                    return False, "issuing UEFI CA certificate absent from PKCS#7"
                if inter["fp"] != MS_CA2011_FP:
                    return False, "issuing CA fingerprint is not the pinned Microsoft UEFI CA 2011"
                inames, inter_path = cert_names(inter["der"], td, "inter")
                if "UEFI CA 2011" not in inames.get("subject", ""):
                    return False, "intermediate subject is not UEFI CA 2011"
                # -partial_chain: the pinned intermediate is the
                # trust anchor here (its own issuer root lives in
                # firmware stores, not in the blob). The attime is
                # inside both certificates' validity windows (the
                # MS signer carries no signingTime attribute; the
                # leaf notBefore is the conservative choice).
                attime = max(int(signing_time), leaf["not_before"], inter["not_before"])
                chk = run_openssl(["verify", "-partial_chain",
                                   "-attime", str(attime),
                                   "-CAfile", inter_path, leaf_path])
                if chk.returncode != 0 or b"OK" not in chk.stdout:
                    return False, "leaf does not verify under pinned UEFI CA 2011 at signing time"
            elif mode == "canonical":
                if "Canonical" not in subject or "Secure Boot Signing" not in subject:
                    return False, f"leaf subject is not Canonical Secure Boot Signing: {subject}"
                if "Canonical Ltd. Master Certificate Authority" not in issuer_s:
                    return False, f"leaf issuer is not the Canonical Master CA: {issuer_s}"
                if leaf["fp"] != CANONICAL_LEAF_FP:
                    return False, "leaf fingerprint is not the pinned Canonical Secure Boot signer"
                if not (leaf["not_before"] <= signing_time <= leaf["not_after"]):
                    return False, "signing time outside leaf validity window"
            else:
                return False, f"unknown mode {mode}"
        return True, f"signer={subject} issuer={issuer_s}"
    except DerError as e:
        return False, str(e)
    except Exception as e:  # never crash into a pass
        return False, f"parse/verify error: {e}"


def main(argv):
    if len(argv) != 3 or argv[1] not in ("microsoft", "canonical"):
        print("usage: pe-verify.py microsoft|canonical <pe-file>", file=sys.stderr)
        return 2
    mode, path = argv[1], argv[2]
    try:
        data = open(path, "rb").read()
        entries, cert_off, cert_size, checksum_off, sec_off = pe_security(data)
    except (OSError, DerError, struct.error) as e:
        print(f"FAIL: {path}: {e}")
        return 1
    if not entries:
        print(f"FAIL: {path}: no Authenticode signature entries")
        return 1
    any_ok = False
    for i, der in enumerate(entries):
        ok, reason = verify_entry(mode, data, der, cert_off, cert_size,
                                  checksum_off, sec_off)
        print(f"{'OK' if ok else 'FAIL'}: entry {i}: {reason}")
        any_ok = any_ok or ok
    return 0 if any_ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
