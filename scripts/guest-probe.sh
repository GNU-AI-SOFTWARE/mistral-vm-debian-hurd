#!/bin/sh
cd /root
rm -rf gnuai-trees && mkdir gnuai-trees
tar xf gnuai-trees.tar.gz -C gnuai-trees 2>&1 | head -3
ls -la gnuai-trees/orchestrator-translator/src/ 2>/dev/null | grep -i "orchestrator-translator$\|\.o$" | head -5
echo "---"
ls -la /root/gnuai-trees/orchestrator-translator/src/orchestrator-translator 2>&1
echo "---"
file /root/gnuai-trees/orchestrator-translator/src/orchestrator-translator 2>&1
echo "---"
df -h / | tail -1
echo PROBE-OK
