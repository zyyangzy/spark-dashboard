#!/bin/sh
# 不重新编译：启动到某个标签并截外屏。  ios/tools/shot.sh <tab> <out.png> [等待秒数] [light|dark] [额外启动参数...]
TAB=$1; OUT=$2; WAIT=${3:-6}; APP=${4:-}; shift 4 2>/dev/null || shift $#
ssh mac "[ -n '$APP' ] && xcrun simctl ui 'iPhone Duo' appearance $APP; xcrun simctl terminate 'iPhone Duo' dev.spark.phone 2>/dev/null; xcrun simctl launch 'iPhone Duo' dev.spark.phone -sparkURL \"\$(defaults read dev.spark.mac sparkURL)\" -startTab $TAB $* >/dev/null; sleep $WAIT; xcrun simctl io 'iPhone Duo' screenshot --display=1 /tmp/phone.png >/dev/null 2>&1"
scp -q mac:/tmp/phone.png "$OUT" && echo "$OUT"
