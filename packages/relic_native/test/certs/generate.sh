#!/bin/sh
# Writes the TLS test material: a CA, an intermediate it signs, and
# localhost leaves. The leaves cover the keys the server takes, an EC P-256
# key as PKCS#8 and as SEC 1, an RSA 2048 key as PKCS#8 and as PKCS#1 and
# an Ed25519 key, the EC key encrypted with the password "relic" as PKCS#8
# under AES-256 and AES-128 and as SEC 1 behind DEK-Info headers, the RSA
# key as PKCS#1 behind the same headers, and what it refuses, an expired
# certificate and the EC key as PKCS#8 under 3DES. One leaf hangs off the
# intermediate, with the chain file holding both, and one hangs four
# intermediates below the CA, with the chain file holding all five. A
# self-signed leaf holds an RSA 2560 key. For client authentication there
# is a client certificate the CA signs, an expired one, one a second,
# unrelated CA signs, and one the first client certificate signs, which is
# no CA, with the chain file holding both. The CAs and the intermediates
# are valid for a century. Apple's verifier, which Dart uses on macOS,
# refuses a server certificate valid for more than 825 days, so the leaves
# expire after that and a rerun renews them. The CA and intermediate keys
# are thrown away, so a rerun replaces it all.
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# ca NAME OUT_CERT SIGNER_CERT SIGNER_KEY: a CA certificate for the key in
# $tmp/NAME_key.pem, self-signed when the signer is the key itself.
ca() {
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$tmp/$1_key.pem"
  if [ "$3" = self ]; then
    openssl req -new -x509 -key "$tmp/$1_key.pem" -out "$2" -days 36500 \
      -subj "/CN=relic_native test $1" \
      -addext "basicConstraints=critical,CA:TRUE" \
      -addext "keyUsage=critical,keyCertSign"
  else
    printf '%s\n' \
      "basicConstraints=critical,CA:TRUE" \
      "keyUsage=critical,keyCertSign" > "$tmp/$1.ext"
    openssl req -new -key "$tmp/$1_key.pem" -out "$tmp/$1.csr" \
      -subj "/CN=relic_native test $1"
    openssl x509 -req -in "$tmp/$1.csr" -CA "$3" -CAkey "$4" \
      -out "$2" -days 36500 -extfile "$tmp/$1.ext"
  fi
}

# leaf NAME KEY SIGNER_CERT SIGNER_KEY [x509 options]: NAME_cert.pem for
# localhost with the key in KEY, signed by the signer.
leaf() {
  name=$1 key=$2 signer_cert=$3 signer_key=$4
  shift 4
  openssl req -new -key "$key" -out "$tmp/$name.csr" -subj "/CN=localhost"
  printf '%s\n' \
    "subjectAltName=DNS:localhost,IP:127.0.0.1,IP:::1" \
    "basicConstraints=critical,CA:FALSE" \
    "extendedKeyUsage=serverAuth" > "$tmp/$name.ext"
  openssl x509 -req -in "$tmp/$name.csr" -CA "$signer_cert" -CAkey "$signer_key" \
    -out "${name}_cert.pem" -days 825 -extfile "$tmp/$name.ext" "$@"
}

# client_leaf NAME SIGNER_CERT SIGNER_KEY [x509 options]: NAME_cert.pem
# and NAME_key.pem for a client, signed by the signer.
client_leaf() {
  name=$1 signer_cert=$2 signer_key=$3
  shift 3
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${name}_key.pem"
  openssl req -new -key "${name}_key.pem" -out "$tmp/$name.csr" \
    -subj "/CN=relic_native test $name"
  printf '%s\n' \
    "basicConstraints=critical,CA:FALSE" \
    "extendedKeyUsage=clientAuth" > "$tmp/$name.ext"
  openssl x509 -req -in "$tmp/$name.csr" -CA "$signer_cert" -CAkey "$signer_key" \
    -out "${name}_cert.pem" -days 825 -extfile "$tmp/$name.ext" "$@"
}

ca ca ca_cert.pem self self
ca intermediate "$tmp/intermediate_cert.pem" ca_cert.pem "$tmp/ca_key.pem"
ca other_ca other_ca_cert.pem self self

client_leaf client ca_cert.pem "$tmp/ca_key.pem"
client_leaf expired_client ca_cert.pem "$tmp/ca_key.pem" \
  -not_before 20200101000000Z -not_after 20200102000000Z
client_leaf other_client other_ca_cert.pem "$tmp/other_ca_key.pem"
client_leaf noca_client client_cert.pem client_key.pem
cat client_cert.pem >> noca_client_cert.pem

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out localhost_key.pem
leaf localhost localhost_key.pem ca_cert.pem "$tmp/ca_key.pem"
openssl ec -in localhost_key.pem -out localhost_sec1_key.pem
openssl pkcs8 -topk8 -v2 aes-256-cbc -v2prf hmacWithSHA256 -passout pass:relic \
  -in localhost_key.pem -out localhost_encrypted_key.pem
openssl pkcs8 -topk8 -v2 aes-128-cbc -v2prf hmacWithSHA1 -passout pass:relic \
  -in localhost_key.pem -out localhost_encrypted_aes128_key.pem
openssl pkcs8 -topk8 -v2 des3 -passout pass:relic \
  -in localhost_key.pem -out localhost_encrypted_des3_key.pem
openssl ec -in localhost_key.pem -aes256 -passout pass:relic \
  -out localhost_legacy_key.pem
openssl ec -in localhost_key.pem -aes128 -passout pass:relic \
  -out localhost_legacy_aes128_key.pem

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out localhost_rsa_key.pem
leaf localhost_rsa localhost_rsa_key.pem ca_cert.pem "$tmp/ca_key.pem"
openssl rsa -traditional -in localhost_rsa_key.pem -out localhost_rsa_pkcs1_key.pem
openssl rsa -traditional -aes256 -passout pass:relic \
  -in localhost_rsa_key.pem -out localhost_rsa_legacy_key.pem

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2560 -out localhost_rsa2560_key.pem
openssl req -new -x509 -key localhost_rsa2560_key.pem -out localhost_rsa2560_cert.pem \
  -days 825 -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1,IP:::1" \
  -addext "basicConstraints=critical,CA:FALSE" \
  -addext "extendedKeyUsage=serverAuth"

openssl genpkey -algorithm Ed25519 -out localhost_ed25519_key.pem
leaf localhost_ed25519 localhost_ed25519_key.pem ca_cert.pem "$tmp/ca_key.pem"

leaf localhost_expired localhost_key.pem ca_cert.pem "$tmp/ca_key.pem" \
  -not_before 20200101000000Z -not_after 20200102000000Z

leaf localhost_chain localhost_key.pem "$tmp/intermediate_cert.pem" "$tmp/intermediate_key.pem"
cat "$tmp/intermediate_cert.pem" >> localhost_chain_cert.pem

ca long1 "$tmp/long1_cert.pem" ca_cert.pem "$tmp/ca_key.pem"
ca long2 "$tmp/long2_cert.pem" "$tmp/long1_cert.pem" "$tmp/long1_key.pem"
ca long3 "$tmp/long3_cert.pem" "$tmp/long2_cert.pem" "$tmp/long2_key.pem"
ca long4 "$tmp/long4_cert.pem" "$tmp/long3_cert.pem" "$tmp/long3_key.pem"
leaf localhost_long localhost_key.pem "$tmp/long4_cert.pem" "$tmp/long4_key.pem"
cat "$tmp/long4_cert.pem" "$tmp/long3_cert.pem" "$tmp/long2_cert.pem" "$tmp/long1_cert.pem" >> localhost_long_cert.pem
