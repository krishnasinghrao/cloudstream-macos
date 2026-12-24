sw_vers; H=/private/tmp/h; mkdir -p $H/a; H2='(version 1)(allow default)'
R="(deny file-write-unlink file-write-create (literal \"$H\"))(deny file-write-create (require-all (subpath \"$H\") (vnode-type SYMLINK)))"
for p in "$H2" "$H2$R"; do echo "== $p"; rm -rf $H /private/tmp/h9; mkdir -p $H
sandbox-exec -p "$p" /bin/bash -c "cd /; echo x > $H/f && echo 'file ok'; mkdir $H/d && echo 'dir ok'; mv $H/f $H/g && echo 'rename ok'; ln -s /etc $H/l && echo 'LINK made'; mv $H /private/tmp/h9 && echo 'HOME moved'; rm -rf $H/* ; rmdir $H && ln -s /etc $H && echo 'HOME replaced'"; ls -la /private/tmp | grep ' h'; done; true
