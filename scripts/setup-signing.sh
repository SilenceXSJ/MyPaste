#!/bin/bash
# One-time, per-user local development identity. No change to trust policies.
set -euo pipefail
set +x
umask 077
export PATH=/usr/bin:/bin
if [[ $# != 0 || $EUID == 0 ]]; then
    echo '请用当前登录用户执行 ./scripts/setup-signing.sh，无需参数或 sudo。' >&2
    exit 2
fi
store="$HOME/Library/Application Support/MyPasteSigning"
pin="$store/identity.sha1"
keychain="$HOME/Library/Keychains/login.keychain-db"
name='MyPaste Local Signing (local.xsj.MyPaste)'
test -f "$keychain" || { echo '未找到当前用户的登录钥匙串。' >&2; exit 1; }
mkdir -p "$store"
work="$(mktemp -d "${TMPDIR:-/tmp}/MyPasteIdentity.XXXXXXXX")"
trap 'rm -r -- "$work"' EXIT
# -v would exclude an untrusted local-only leaf. Use an exact label and
# fingerprint. Never silently rotate a missing or locked identity.
get_identity() {
    security find-identity -p codesigning "$keychain" |
        awk -v cn="$name" -F'"' '$2==cn {split($1,a," ");print a[2]}' | sort -u
}
identity="$(get_identity)"
if [[ -f "$pin" ]]; then
    if [[ ! "$identity" =~ ^[A-F0-9]{40}$ || "$identity" != "$(cat "$pin")" ]]; then
        echo '原本机签名不可用。请检查登录钥匙串，不会自动生成替代证书。' >&2
        exit 1
    fi
elif [[ -n "$identity" ]] || security find-certificate -c "$name" "$keychain" >/dev/null 2>&1; then
    echo '钥匙串中已有同名证书，请先核对本机签名记录。' >&2
    exit 1
else
    cat > "$work/identity.cnf" <<EOF
[req]
distinguished_name = subject
x509_extensions = signing
prompt = no
[subject]
CN = $name
[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF
    # Keep private bytes in memory. Only the public certificate is a file.
    # The PKCS#12 stream travels directly into Security.framework over a pipe.
    private_key="$(openssl req -newkey rsa:3072 -sha256 -x509 -nodes -days 3650 \
        -config "$work/identity.cnf" -out "$work/public.pem" -keyout /dev/stdout)"
    identity="$(openssl x509 -fingerprint -noout -sha1 -in "$work/public.pem" | cut -d= -f2 | tr -d :)"
    [[ "$identity" =~ ^[A-F0-9]{40}$ ]]
    printf '%s\n' "$private_key" | openssl pkcs12 -export -inkey /dev/stdin \
        -in "$work/public.pem" -name "$name" -passout pass:pipe |
        security import /dev/stdin -k "$keychain" -f pkcs12 -P pipe -x -T /usr/bin/codesign
    unset private_key
    [[ "$(get_identity)" == "$identity" ]] || { echo '钥匙串未返回匹配的签名身份。' >&2; exit 1; }
    (set -C; printf '%s\n' "$identity" > "$pin")
fi
echo 'MyPaste 本机签名已配置。仅用于此 Mac，未添加系统信任或进行 Apple 公证。'
