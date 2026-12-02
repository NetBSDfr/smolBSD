# smolrun: rename the qemufwcfg mount helper so that basicrc's shared
# loader (/etc/include/qemufwcfg) never runs: it eval-exports each
# opt/org.smolbsd.var.* value, which mangles multi-word values and, for
# values containing | or ;, hangs the boot (the eval'd pipeline's tail
# reads the console). smolrun's /etc/rc mounts fw_cfg itself via this
# renamed helper and reads the raw file content.
mv sbin/mount_qemufwcfg sbin/qemufwcfg-mount
