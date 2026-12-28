#!/bin/zsh
# Runs every check at once against a throwaway WebDAV server (macOS's own Apache) on localhost.
# "live" uses arXiv, Crossref and OpenAlex, "published" also Semantic Scholar and OpenReview; "zotero" reads ~/Zotero into a temporary folder and "fulltext" only reads the library; each is skipped without its folder.
cd "${0:A:h}"
mkdir -p .build
swift build --product Check > .build/check.log 2>&1 || { grep error: .build/check.log; exit 1; }
bin="$(swift build --show-bin-path)/Check"
t=$(mktemp -d); port=$((20000 + RANDOM % 20000)); pass=$(uuidgen)
mkdir $t/dav
/usr/sbin/htpasswd -bc $t/users test $pass 2>/dev/null
m=/usr/libexec/apache2
cat > $t/httpd.conf <<C
ServerRoot "$t"
ServerName localhost
Listen 127.0.0.1:$port
PidFile "$t/pid"
ErrorLog "$t/error.log"
LoadModule mpm_prefork_module $m/mod_mpm_prefork.so
LoadModule unixd_module $m/mod_unixd.so
LoadModule authn_core_module $m/mod_authn_core.so
LoadModule authn_file_module $m/mod_authn_file.so
LoadModule authz_core_module $m/mod_authz_core.so
LoadModule authz_user_module $m/mod_authz_user.so
LoadModule auth_basic_module $m/mod_auth_basic.so
LoadModule dav_module $m/mod_dav.so
LoadModule dav_fs_module $m/mod_dav_fs.so
DocumentRoot "$t/dav"
DavLockDB "$t/lock"
<Directory "$t/dav">
  Dav On
  LimitRequestBody 2000000
  AuthType Basic
  AuthName test
  AuthUserFile "$t/users"
  Require valid-user
</Directory>
C
# As a daemon it gets its own process group; Apache signals its whole group when it stops.
/usr/sbin/httpd -f $t/httpd.conf
trap 'kill $(cat $t/pid); sleep 0.5; rm -rf $t' EXIT
trap 'exit 1' INT TERM  # else the line above is not run
for i in {1..50}; do curl -s -o /dev/null localhost:$port && break; sleep 0.1; done

run() {
  "$bin" "$@" > $t/$1.log 2>&1
  case $? in 0) echo "PASS $1";; 75) echo "SKIP $1";; *) echo "FAIL $1";; esac > $t/$1.result  # 75: a website is limiting requests
}
(
  run core &
  run typing &
  run webdav http://127.0.0.1:$port/ test $pass $t/dav &
  run live &
  run published &
  [[ -f ~/Zotero/zotero.sqlite ]] && run zotero ~/Zotero &
  for l in ~/Library/Application\ Support/Sheaf ~/PaperLite; do [[ -d $l/files ]] && { run fulltext $l/files; break; }; done &
  wait
)
for r in $t/*.result; do cat $r ${r%.result}.log; done
if grep -q FAIL $t/*.result; then tail -5 $t/error.log; exit 1; fi
