#!/bin/bash

mkdir -p "$HOME/certs"
cd "$HOME/certs"

# create private key for CA (certificate authority)
# ca-private-key.pem will be used by the CA to sign all certificates, must be kept secret
openssl genrsa -out ca-private-key.pem 2048
# create self-signed X509 certificate, ca-cert.pem, for CA (certificate authority)
openssl req -x509 -new -nodes -key ca-private-key.pem -sha256 -days 365 -out ca-cert.pem -subj /C=US/ST=CA/L=Somewhere/O=Someone/CN=FoobarCA

# create server private key (server-private-key.pem)
openssl genrsa -out server-private-key.pem 2048
# create servers certificate signing request (CSR)
# CSR contains the common name(s) you want your certificate to secure, information about your company, and your public key (taken from provided private key)
# server.csr is used by CA (certificate authority) to issue a certificate for the server
openssl req -new -sha256 -key server-private-key.pem -subj /C=US/ST=CA/L=Somewhere/O=Someone/CN=Foobar -out server.csr
# create signed X509 certificate for the server (signed by CA)
# server-cert.pem is the public server certificate that validates server has been trusted by the CA (certificate authority)
openssl x509 -req -in server.csr -CA ca-cert.pem -CAkey ca-private-key.pem -CAcreateserial -out server-cert.pem -days 365 -sha256

# create client private key (client-private-key.pem)
openssl genrsa -out client-private-key.pem 2048
# create clients certificate signing request (CSR)
# CSR contains the common name(s) you want your certificate to secure, information about your company, and your public key (taken from provided private key)
# client.csr is used by CA (certificate authority) to issue a certificate for the client
openssl req -new -sha256 -key client-private-key.pem -subj /C=US/ST=CA/L=Somewhere/O=Someone/CN=Foobar -out client.csr
# create X509 certificate for the client (signed by CA)
# client-cert.pem is the public client certificate that validates client has been trusted by the CA (certificate authority)
openssl x509 -req -in client.csr -CA ca-cert.pem -CAkey ca-private-key.pem -CAcreateserial -out client-cert.pem -days 365 -sha256