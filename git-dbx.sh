#!/bin/sh
# dbx-ohos 专用 git 包装：仓库属主是 file_manager(20001006)，我们是 hq 用户，
# 必须绕过 dubious ownership 检查；用工程内 gitconfig 不改用户全局配置。
export GIT_CONFIG_GLOBAL=/storage/Users/currentUser/project/dbx-ohos/gitconfig
exec git "$@"
