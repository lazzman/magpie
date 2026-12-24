#!/usr/bin/env bash
# Magpie 固定 15 条定制验证套件（在干净的 REBASED_HEAD 工作树根目录执行）
# 覆盖两项本地定制：路由 first-token 处理与个人 Release 镜像更新（Go / CLI / JS / i18n / Playwright）。
# 任一命令失败或 go test 输出 "[no tests to run]" 均立即以非零退出阻断发布。

set -euo pipefail

run_go_test() {
    local output=""
    local rc=0
    printf 'VALIDATION_COMMAND=%s\n' "$*"
    output=$("$@" 2>&1) || rc=$?
    printf '%s\n' "$output"
    if [ "$rc" -ne 0 ]; then
        printf 'VALIDATION_FAILED=exit-code-%d\n' "$rc" >&2
        return "$rc"
    fi
    case "$output" in
        *"[no tests to run]"*)
            printf 'VALIDATION_FAILED=selected-tests-not-found\n' >&2
            return 1
            ;;
    esac
}

run_check() {
    printf 'VALIDATION_COMMAND=%s\n' "$*"
    "$@"
}

# 1-5: Go / CLI / GUI 单元测试
run_go_test go test -tags nogui ./internal/gateway -run 'TestGroupFirst(Token|VisibleText)|TestVisibleTextEventAcrossProtocols' -count=1
run_go_test go test -tags nogui ./internal/provider -run 'TestGroupDefaults' -count=1
run_go_test go test -tags nogui ./internal/cli -run 'TestGroupAddSetRemove|TestUpdateMirrorSays' -count=1
run_go_test go test -tags nogui ./internal/update -count=1
run_go_test go test -tags nogui ./internal/gui -run 'TestWhatsNewTellsFailureFromNone' -count=1

# 6-12: JavaScript 语法检查
run_check node --check internal/gui/assets/plugins/routing/client.js
run_check node --check internal/gui/assets/plugins/routing/i18n.js
run_check node --check internal/gui/assets/updatesource.js
run_check node --check scripts/mirror-personal-release.mjs
run_check node --check scripts/personal-release-sign.mjs
run_check node --check scripts/personal-release-notes.mjs
run_check node --check scripts/personal-release-local.mjs

# 13-15: Playwright 浏览器回归与 i18n 检查
run_check node --test internal/gui/tests/group-first-token.test.cjs
run_check node --test internal/gui/tests/settings-update-source.test.cjs internal/gui/tests/update-mirror.test.cjs
run_check node --test internal/gui/tests/i18n-keys.test.cjs internal/gui/tests/i18n-en-no-cjk.test.cjs
