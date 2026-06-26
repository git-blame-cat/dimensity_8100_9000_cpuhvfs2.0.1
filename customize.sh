
conf=/data/eem_offset.conf

echo '# Little Cores(0-3)
little=0
# Middle Cores(4-6)
middle=0
# Big Cores(7)
big=0
# CCI
cci=0' > $conf

echo '配置位于 /data/eem_offset.conf'
echo '模块开机120秒后才会开始生效'
echo '无需担心电压设置过低导致无法开机'

echo '降压可能导致稳定性下降频繁死机！'
echo '请酌情调整电压'
