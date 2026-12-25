#!/usr/bin/env bash
# Certificates for the player test set's HTTPS servers, valid for 127.0.0.1:
# trusted.pem/.key signed by authority.pem, which the Mac has to be told to
# trust (the CI workflow does, on its throwaway Mac), and untrusted.pem/.key,
# signed by nobody.
#
# usage: make_certificates.sh FOLDER
set -euo pipefail
folder="${1:?usage: make_certificates.sh FOLDER}"
mkdir -p "$folder"
cd "$folder"
cat >openssl.conf <<'CONF'
[req]
distinguished_name = name
[name]
[authority]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
[server]
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
subjectAltName = IP:127.0.0.1, DNS:localhost
CONF
new_key=(-config openssl.conf -newkey rsa:2048 -nodes -sha256)
openssl req -x509 "${new_key[@]}" -extensions authority -keyout authority.key -out authority.pem -days 30 -subj "/CN=Player test set authority" 2>/dev/null
openssl req "${new_key[@]}" -keyout trusted.key -out trusted.csr -subj "/CN=127.0.0.1" 2>/dev/null
openssl x509 -req -sha256 -in trusted.csr -CA authority.pem -CAkey authority.key -set_serial 2 -days 30 \
    -extfile openssl.conf -extensions server -out trusted.pem 2>/dev/null
openssl req -x509 "${new_key[@]}" -extensions server -keyout untrusted.key -out untrusted.pem -days 30 -subj "/CN=127.0.0.1" 2>/dev/null
rm -f authority.key trusted.csr openssl.conf
