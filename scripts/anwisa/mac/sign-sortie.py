#!/usr/bin/env python3
"""Keep Sortie's local macOS code identity stable across builds. No TCC changes."""
import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import re
import secrets
import ssl
import subprocess
import sys
import tempfile

IDENTIFIER = 'com.anwisa.sortie'
NAME = 'Anwisa Sortie Signing'


class SigningError(RuntimeError):
    pass


def command(*args, input=None):
    # Never relay tool output: import diagnostics may contain private material.
    try:
        result = subprocess.run(list(map(str, args)), capture_output=True, text=True, timeout=90, input=input)
    except (OSError, subprocess.SubprocessError):
        raise SigningError(Path(str(args[0])).name + ' unavailable or timed out') from None
    if result.returncode:
        reason = next((message for message in ('User interaction is not allowed', 'MAC verification failed',
                       'The user name or passphrase you entered is not correct', 'Unknown format in import', 'CSSMERR_TP_NOT_TRUSTED', 'errSecInternalComponent',
                       'unable to build chain to self-signed root')
                       if message.lower() in result.stderr.lower()), 'unlock the login keychain and retry')
        raise SigningError(' '.join(map(str, args[:2])) + ' failed: ' + reason)
    return result.stdout + result.stderr


def certificate():
    result = subprocess.run(['security', 'find-certificate', '-a', '-c', NAME, '-p'],
                            capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise SigningError('cannot inspect signing certificates; unlock the login keychain and retry')
    certs = re.findall(r'-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----', result.stdout, re.S)
    if not certs:
        return None
    if len(certs) != 1:
        raise SigningError('expected exactly one ' + NAME + ' certificate; do not replace the existing identity')
    return hashlib.sha1(ssl.PEM_cert_to_DER_cert(certs[0])).hexdigest().upper()


def identity():
    state = Path.home() / 'Library/Application Support/anwisa/sortie-signing'
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (state / 'identity.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        pin = state / 'certificate.sha1'
        fingerprint = certificate()
        if pin.exists() and pin.read_text().strip() != fingerprint:
            raise SigningError('persistent signing certificate missing or changed; restore it from Keychain, do not regenerate')
        if fingerprint is None:
            # Only generated material is written here, in a private temporary directory.
            # No existing keychain secret or password is read, printed or persisted.
            keychain = command('security', 'default-keychain', '-d', 'user').strip().strip('"')
            with tempfile.TemporaryDirectory(prefix='sortie-identity-') as scratch:
                work = Path(scratch)
                os.chmod(work, 0o700)
                config = work / 'certificate.cnf'
                config.write_text('[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=signing\n'
                                  '[dn]\nCN=' + NAME + '\n[signing]\nbasicConstraints=critical,CA:false\n'
                                  'keyUsage=critical,digitalSignature\nextendedKeyUsage=codeSigning\n')
                command('openssl', 'req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes', '-sha256',
                        '-days', '7300', '-config', config, '-keyout', work / 'private-key', '-out', work / 'certificate')
                password = secrets.token_urlsafe(32)
                command('openssl', 'pkcs12', '-export', '-keypbe', 'PBE-SHA1-3DES', '-certpbe', 'PBE-SHA1-3DES',
                        '-macalg', 'sha1', '-inkey', work / 'private-key',
                        '-in', work / 'certificate', '-out', work / 'identity.p12', '-passout', 'stdin', input=password + '\n')
                # Only Apple's codesign can use this key without an access prompt. No -A,
                # trust settings, partition-list changes, or keychain passwords.
                command('security', 'import', work / 'identity.p12', '-k', keychain, '-P', password, '-x',
                        '-T', '/usr/bin/codesign')
            fingerprint = certificate()
            if fingerprint is None:
                raise SigningError('certificate import incomplete; inspect the login keychain')
        pin.write_text(fingerprint + '\n')
        return fingerprint


def requirement(fingerprint):
    return 'identifier "' + IDENTIFIER + '" and certificate leaf = H"' + fingerprint.lower() + '"'


def check(binary, fingerprint=None):
    details = command('codesign', '-d', '-v', binary)
    if ('Identifier=' + IDENTIFIER + '\n') not in details or 'Signature=adhoc' in details:
        raise SigningError('expected certificate signature with identifier ' + IDENTIFIER)
    dr = command('codesign', '-d', '-r-', binary)
    if fingerprint is None:
        fingerprint = certificate()
    pin = Path.home() / 'Library/Application Support/anwisa/sortie-signing/certificate.sha1'
    if pin.exists() and pin.read_text().strip() != fingerprint:
        raise SigningError('signing certificate differs from the persistent fingerprint')
    if fingerprint is None or ('designated => ' + requirement(fingerprint)) not in dr.splitlines():
        raise SigningError('designated requirement does not match the persistent certificate')
    command('codesign', '--verify', '--strict', '-R', '=' + requirement(fingerprint), binary)


def sign(binary):
    if sys.platform != 'darwin':
        return  # Linux builds are validated in CI and are never macOS install artifacts.
    fingerprint = identity()
    try:
        check(binary, fingerprint)
        return
    except SigningError:
        pass
    command('codesign', '--force', '--sign', fingerprint, '--identifier', IDENTIFIER,
            '--timestamp=none', '--requirements', '=designated => ' + requirement(fingerprint), binary)
    check(binary, fingerprint)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='Read-only health check, never create an identity')
    parser.add_argument('binary', type=Path)
    args = parser.parse_args()
    try:
        if args.check:
            check(args.binary)
            print('sortie signing: certificate, identifier=' + IDENTIFIER)
        else:
            sign(args.binary)
    except (SigningError, OSError, subprocess.SubprocessError) as error:
        print('sortie signing: ' + str(error), file=sys.stderr)
        sys.exit(1)
