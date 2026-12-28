# Mokuku（墨咕）交付

应用修复或功能变更验证通过后，发布到 `go1f/mokuku` 的 GitHub Releases，除非用户明确要求暂缓。按 [发布流程](docs/updating.md#发布流程)提交源码、推送版本标签，**安装包仅打包与上传 DMG（不生成也不上传 ZIP）**，连同 `.dmg.sha256`、签名更新清单 `update.json` 和插件商店清单 `extensions.json`（共 4 个资产）。核验公开下载和自动更新入口后再结束交付。
