# ivy-rexel

本地 Ivy 适配，参照 [consult-rexel](https://github.com/dakra/rexel/tree/a89dd50dea84081ca5af53c1f598f291cb9ca2bd/extensions/consult-rexel) 的会话发现、预览和操作流程。依赖 Ivy、Rexel 0.6.0 及其 Ghostel 依赖，不需要 Consult、consult-ghostel 或 Embark。

## 命令

| 命令 | 本地快捷键 | 行为 |
| --- | --- | --- |
| `ivy-rexel` | `SPC o x s` | 列出已打开终端和已连接服务器上的其他会话，优先显示当前项目会话的终端 |
| `ivy-rexel-project` | `SPC o x P` | 连接项目会话后，列出该会话的终端及项目目录下的独立 Ghostel 终端 |
| `ivy-rexel-tab` | `SPC o x t` | 选择当前终端所属会话的标签；终端外先选已连接会话。预览布局，确认后按布局重建当前 frame 的窗口 |
| `ivy-rexel-mode` | 自动启用 | 将 Rexel 原生的终端/标签选择接入 Ivy 预览，并给 Ivy buffer 列表添加 `M-o R` 菜单 |

前两个命令支持输入未匹配的名称来新建同名标签，也提供明确的新建入口。带前缀参数时分别转交给原生 `rexel` / `rexel-project`，保留其新建、编号选择等语义。远程会话显示服务器名称，同名项目不会跨服务器混选。

终端预览显示已有 buffer；未打开会话的预览读取活动标签焦点终端末尾最多 16 KiB 文本。取消选择会恢复原窗口，布局预览只清理自己创建的分屏。会话列表最多等待 1.5 秒，超时后保留已返回的结果。

## Ivy 操作

在 `ivy-rexel` / `ivy-rexel-project` 中按 `M-o`：

| 键 | 操作 |
| --- | --- |
| `o` | 打开终端或连接会话，默认动作 |
| `d` | 断开所属会话，保留服务器上的程序 |
| `r` | 重命名所属会话 |
| `x` | 关闭所选 Rex 终端，沿用 Rexel 的确认提示 |
| `k` | 确认后销毁所属会话及其程序 |

普通 Ivy / Doom buffer 列表中的 `M-o R` 可以打开会话浏览器；选中 Rex buffer 时还提供断开、重命名会话和关闭终端。独立 Ghostel buffer 只支持打开，不支持 Rex 会话操作。已有自定义 `R` 动作会保留。

## 设置与验证

`lisp/tools.el` 负责相对路径加载、启用 mode 和快捷键。可设置：

```elisp
(setq ivy-rexel-preview nil)                 ; 关闭自动预览
(setq ivy-rexel-include-ghostel-buffers nil)  ; 仅列出 Rex 终端
```

扩展使用 Rexel 私有协议和布局函数，与 `packages.el` 中固定的 Rexel 版本一起维护。升级 Rexel 时应重新验证。当前运行的旧 Ghostel 原生模块需要重启 Emacs 才能升级；实际连接还要求 Rex 服务支持 API revision 16 或更新版本。

在 `.doom.d` 目录运行测试（路径使用当前配置的 Emacs 32 straight build，可按安装位置调整）：

```sh
emacs -Q --batch \
  --eval '(dolist (pkg (quote (compat ghostel websocket rexel ivy)))
            (add-to-list (quote load-path)
              (expand-file-name (symbol-name pkg)
                "~/.emacs.d/.local/straight/build-32.0.50/")))' \
  -L extensions/ivy-rexel \
  -l extensions/ivy-rexel/tests/ivy-rexel-tests.el \
  -f ert-run-tests-batch-and-exit
```

测试使用真实 Ivy 的选择流程和 Emacs 窗口，替换 Rex 网络调用，不操作实际会话；覆盖选择值、项目上下文、超时/断线、取消与预览恢复、异步响应以及动作确认。实际终端渲染和服务器互操作需另行验证。
