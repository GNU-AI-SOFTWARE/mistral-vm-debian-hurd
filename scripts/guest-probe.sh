#!/bin/sh
# guest-probe.sh — merged probe: unpack gnuai-trees.tar.gz, report the
# orchestrator binary, and try a configure+build of neuron-translator.
cd /root
rm -rf gnuai-trees && mkdir gnuai-trees
tar xf gnuai-trees.tar.gz -C gnuai-trees 2>&1 | head -3
echo "--- orchestrator:"
ls -la gnuai-trees/orchestrator-translator/src/ 2>/dev/null | grep -i "orchestrator-translator$\|\.o$" | head -5
ls -la /root/gnuai-trees/orchestrator-translator/src/orchestrator-translator 2>&1
file /root/gnuai-trees/orchestrator-translator/src/orchestrator-translator 2>&1
echo "--- disk:"
df -h / | tail -1
echo "--- neuron-translator build:"
cd gnuai-trees/neuron-translator
find . -name Makefile.in -exec touch {} + 2>/dev/null; touch configure config.h.in 2>/dev/null
make clean >/dev/null 2>&1
./configure > /tmp/conf.log 2>&1 || { echo CONF-FAIL; tail -5 /tmp/conf.log; exit 1; }
make -j2 > /tmp/make.log 2>&1 || { echo MAKE-FAIL; grep -B2 -E "error:|Error" /tmp/make.log | head -15; exit 1; }
ls -la src/sigmoid-neuron-translator && echo BUILD-OK
echo PROBE-OK
