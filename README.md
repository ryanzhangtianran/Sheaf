# PaperLite

Mac 原生的轻量文献管理器：SwiftUI + PDFKit，没有浏览器内核，没有第三方依赖。

## 功能

- 在设置里从 Zotero 导入条目、分类、标签、笔记、PDF 和批注。只读取 Zotero 的数据，不会改动它
- 在线检索并导入 arXiv（含 PDF）和 IEEE（元数据来自 Crossref，不需要 API key）
- PDF 阅读、查找、高亮，高亮直接写进 PDF
- 文献按标题、作者、年份、出处、添加日期分列显示，点表头排序；信息和笔记在右侧栏，默认收起
- 像 Zotero 一样的标签页：双击文献打开，拖动排序，中键或 ⌘W 关闭，⇧⌘T 恢复，⌘1 到 ⌘9 和 ⌃Tab 切换，下次启动时恢复。只有当前标签的 PDF 留在内存里
- 用 macOS 自带的翻译功能翻译所选文字、当前页或摘要
- WebDAV 手动同步条目和 PDF，只使用服务器上的 `paperlite/` 文件夹
- 联网核对文章是否已正式发表（arXiv 说明、Semantic Scholar、Crossref、OpenReview，不需要 API key）；投稿中、被拒和 workshop 的不算
- 复制或导出 BibTeX，已正式发表的自动用正式版（会议或期刊、年份、页码、DOI），也可以单独复制预印本版

## 构建

需要 macOS 14.4 以上和 Xcode 命令行工具，不需要完整的 Xcode。

```bash
./build-app.sh && open PaperLite.app
```

文献库在 `~/PaperLite`，可以用环境变量 `PAPERLITE_HOME` 改位置。

## 测试

```bash
./test.sh
```

会用系统自带的 Apache 在本机临时起一个 WebDAV 服务器，并联网测试 arXiv 和 Crossref。

## 同步规则

- 两边都改过同一个文件：采用服务器版本，本机版本存到 `conflicts/`
- 一边删除、另一边修改：保留修改
- 别处删除的文件：移到本机废纸篓
- 将要大量删除时：先停下来询问

## 已知问题

- 连续翻看 20 个大 PDF 后，内存约 300 MB，图多的页面会短暂升到约 600 MB，关闭 PDF 后约 70 MB
- 为了省内存，只有扫描版 PDF 会识别图片里的文字；普通 PDF 插图里的字不能选中
- IEEE 检索结果大多没有摘要，PDF 需要自己有订阅权限并手动下载
- 没有 Word 插件、浏览器插件和 PDF 全文搜索
