#!/bin/sh
# Takes a Raft snapshot of OpenBao, checks it, encrypts it with age and uploads it to S3-compatible storage.
# Usage: openbao-snapshot.sh take DIR TOKEN_FILE | upload DIR | verify FILE
# Environment: BAO_ADDR, BAO_CACERT, S3_ENDPOINT, S3_BUCKET, S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY, BUILD_ID, AGE_RECIPIENT, AGE_URL, AGE_SHA256
# Exit codes: 0 done, 1 failed, 2 misuse
# standard S01: it runs in the Pods of the snapshot job, on images that have a POSIX sh and no bash
# standard S03: POSIX sh has no pipefail and no ERR trap; every command whose failure counts is checked by itself
set -eu
set +x # a trace would print the token or the keys
umask 077

usage() {
  cat <<'EOS'
openbao-snapshot.sh: what the CronJob of gitops/openbao/snapshot.yaml runs in the cluster.

Usage: openbao-snapshot.sh take DIR TOKEN_FILE
       openbao-snapshot.sh upload DIR
       openbao-snapshot.sh verify FILE
       openbao-snapshot.sh -h

take     log in as the role bao-snapshot, save DIR/openbao.snap and check it (the OpenBao image).
upload   check DIR/openbao.snap again, fetch age (its SHA-256 is pinned), encrypt to AGE_RECIPIENT, remove the plaintext, check the
         age header, upload openbao/BUILD_ID/<UTC time>.snap.age with If-None-Match: * and compare the size read back (an image with
         curl). Nothing is listed or deleted.
verify   only the check: a snapshot is a gzipped tar with meta.json, state.bin, SHA256SUMS and SHA256SUMS.sealed. An empty file, a
         cut-off one (gzip's own check of length and checksum) and a part that does not match SHA256SUMS fail.

Environment:
  BAO_ADDR               OpenBao's address (take)
  BAO_CACERT             the CA of its certificate (take)
  S3_ENDPOINT            from the Secret openbao-snapshot-s3 (upload), with the next five; given to curl on its standard input
  S3_BUCKET              the bucket
  S3_ACCESS_KEY_ID       the upload key
  S3_SECRET_ACCESS_KEY   and its secret
  BUILD_ID               the cluster's build id, the folder of its copies
  AGE_RECIPIENT          the public recipient the snapshot is encrypted to
  AGE_URL                the pinned age release (upload)
  AGE_SHA256             and its SHA-256
Exit codes:
  0    done
  1    failed; nothing was uploaded, or the message says what was
  2    misuse
EOS
}

stop() {
  echo "openbao-snapshot: $1" >&2
  exit 1
}

# verify FILE: the snapshot is whole.
verify() {
  [ -s "$1" ] || stop "the snapshot is empty"
  gzip -t "$1" 2>/dev/null || stop "the snapshot is cut off or unreadable (gzip)"
  parts=$(tar -tzf "$1") || stop "the snapshot is cut off or unreadable (tar)"
  for part in meta.json state.bin SHA256SUMS SHA256SUMS.sealed; do
    printf '%s\n' "${parts}" | grep -qxF "${part}" || stop "the snapshot has no ${part}"
  done
  for part in meta.json state.bin; do
    want=$(tar -xzOf "$1" SHA256SUMS | awk -v n="${part}" '$2 == n { print $1 }')
    got=$(tar -xzOf "$1" "${part}" | sha256sum | cut -d ' ' -f 1)
    [ -n "${want}" ] && [ "${want}" = "${got}" ] || stop "${part} in the snapshot does not match SHA256SUMS"
  done
}

take() {
  snap="$1/openbao.snap"
  rm -f "${snap}"
  BAO_TOKEN=$(bao write -field=token auth/kubernetes/login role=bao-snapshot jwt=@"$2" </dev/null) || stop "the login as bao-snapshot failed"
  export BAO_TOKEN
  # whatever goes wrong from here, no plaintext and no token stay
  trap 'bao token revoke -self </dev/null >/dev/null 2>&1 || true; [ "${done_ok:-0}" = 1 ] || rm -f "${snap}"' EXIT
  trap 'exit 1' HUP INT TERM
  echo "taking the snapshot"
  bao operator raft snapshot save "${snap}" </dev/null || stop "OpenBao gave no whole snapshot"
  verify "${snap}"
  done_ok=1
  echo "took a snapshot of $(($(wc -c <"${snap}"))) bytes"
}

# s3 ARG...: one request; the URL and the key go to curl on stdin. Prints the HTTP status, 000 without an answer.
# shellcheck disable=SC2154 # the keys come from the Secret; upload refuses an empty one
s3() {
  printf 'url = "%s"\nuser = "%s:%s"\naws-sigv4 = "aws:amz:auto:s3"\n' "${url}" "${S3_ACCESS_KEY_ID}" "${S3_SECRET_ACCESS_KEY}" |
    # not wrapped: it runs in the Pod, on POSIX sh without the library
    curl -q -s -K - --proto '=https' --max-time 300 -w '%{http_code}' "$@" || printf ' (curl failed)'
}

# shellcheck disable=SC2154 # the variables come from the Secret and the manifest; the loop below refuses an empty one
upload() {
  plain="$1/openbao.snap" enc="$1/openbao.snap.age"
  trap 'rm -f "${plain}" "${enc}"' EXIT
  trap 'exit 1' HUP INT TERM
  for name in S3_ENDPOINT S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY BUILD_ID AGE_RECIPIENT AGE_URL AGE_SHA256; do
    eval "value=\${${name}:-}"
    [ -n "${value}" ] || stop "no ${name}: without the Secret openbao-snapshot-s3 there is nowhere to upload to (docs/operations/openbao.md, \"Snapshots\")"
    case "${value}" in
      *\"* | *\\* | *' '*) stop "${name} holds a quote, a backslash or a space (the value is not shown)" ;;
    esac
  done
  case "${S3_ENDPOINT}" in
    https://*) ;;
    *) stop "S3_ENDPOINT must start with https:// (the value is not shown)" ;;
  esac
  verify "${plain}"
  tools=$(mktemp -d)
  # not wrapped: it runs in the Pod, on POSIX sh without the library
  curl -q -fsS -L --proto '=https' --proto-redir '=https' --max-time 120 -o "${tools}/age.tgz" "${AGE_URL}" || stop "could not download age"
  echo "${AGE_SHA256}  ${tools}/age.tgz" | sha256sum -c - >/dev/null 2>&1 || stop "the downloaded age does not have the pinned SHA-256"
  tar -xzf "${tools}/age.tgz" -C "${tools}" age/age || stop "the age release holds no age/age"
  "${tools}/age/age" -r "${AGE_RECIPIENT}" -o "${enc}" "${plain}" || stop "age could not encrypt the snapshot"
  rm -f "${plain}"
  [ "$(head -c 21 "${enc}")" = "age-encryption.org/v1" ] || stop "the file has no age header: it is not uploaded"
  size=$(($(wc -c <"${enc}")))
  object="openbao/${BUILD_ID}/$(date -u +%Y%m%dT%H%M%SZ).snap.age"
  url="${S3_ENDPOINT%/}/${S3_BUCKET}/${object}"
  sum=$(sha256sum <"${enc}" | cut -d ' ' -f 1)
  code=$(s3 -T "${enc}" -H 'If-None-Match: *' -H "x-amz-content-sha256: ${sum}" -o "${tools}/answer")
  case "${code}" in
    200) ;;
    412) stop "${object} exists already: an object is never overwritten" ;;
    *) stop "the upload of ${object} was refused: HTTP ${code} $(sed -n 's/.*<Code>\([A-Za-z]*\)<\/Code>.*/\1/p' "${tools}/answer" 2>/dev/null)" ;;
  esac
  code=$(s3 -I -o "${tools}/head")
  [ "${code}" = 200 ] || stop "${object} could not be read back: HTTP ${code}"
  there=$(tr -d '\r' <"${tools}/head" | awk 'tolower($1) == "content-length:" { print $2 }')
  [ "${there}" = "${size}" ] || stop "${object} has the size ${there:-unknown} in the store, not ${size}"
  echo "uploaded ${object} (${size} bytes)"
}

case "${1:-}" in
  -h | --help)
    usage
    exit 0
    ;;
  -*)
    {
      echo "openbao-snapshot: unknown option: $1"
      echo "Usage: openbao-snapshot.sh take DIR TOKEN_FILE | upload DIR | verify FILE"
      echo "Run $0 -h for the full help."
    } >&2
    exit 2
    ;;
  take)
    [ $# -eq 3 ] || {
      usage >&2
      exit 2
    }
    take "$2" "$3"
    ;;
  upload)
    [ $# -eq 2 ] || {
      usage >&2
      exit 2
    }
    upload "$2"
    ;;
  verify)
    [ $# -eq 2 ] || {
      usage >&2
      exit 2
    }
    verify "$2"
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
