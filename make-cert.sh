#!/bin/bash
# 在登录钥匙串里创建一个本地自签名代码签名证书 "QuickTranslate Dev"。
# 用固定身份签名后，重编译不会让辅助功能授权失效（ad-hoc 签名每次都是“新程序”）。
# 会弹出钥匙串/管理员密码确认，请自己在终端运行。
set -euo pipefail
NAME="QuickTranslate Dev"
if security find-identity -v -p codesigning | grep -q "\"$NAME\""; then
  echo "可用的签名身份 \"$NAME\" 已存在"; exit 0
fi
if security find-certificate -c "$NAME" >/dev/null 2>&1; then
  echo "证书 \"$NAME\" 已在钥匙串里但未被信任，重新设置信任…"
  T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
  security find-certificate -c "$NAME" -p > "$T/cert.pem"
  security add-trusted-cert -r trustRoot -p codeSign -k ~/Library/Keychains/login.keychain-db "$T/cert.pem"
  security find-identity -v -p codesigning | grep "$NAME"; exit 0
fi
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cfg" <<CFG
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$NAME
[ext]
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
basicConstraints=critical,CA:false
CFG
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cfg" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem"
PASS="qt-$RANDOM$RANDOM"
openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -name "$NAME" -out "$TMP/id.p12" -passout "pass:$PASS" 2>/dev/null \
 || openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -name "$NAME" -out "$TMP/id.p12" -passout "pass:$PASS"
security import "$TMP/id.p12" -k ~/Library/Keychains/login.keychain-db -P "$PASS" -T /usr/bin/codesign
# 信任该证书用于代码签名（会要求输入密码）
security add-trusted-cert -r trustRoot -p codeSign -k ~/Library/Keychains/login.keychain-db "$TMP/cert.pem"
security find-identity -v -p codesigning | grep "$NAME"
echo "完成。之后 ./build.sh 会自动用它签名。"
