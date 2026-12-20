# markitdown vs pandoc(阶段 2 对比)

样本:`/tmp/cmp/sample.md` → pandoc 转 docx;手写 sample.html。

| 输入 | markitdown | pandoc | 结论 |
|---|---|---|---|
| .docx | `# 标题 / 正文 / * 项` | `# 标题 / 正文 / - 项` | 等价,仅 bullet 符号不同 |
| .html | 标题+正文,干净 | 标题+正文,干净 | 等价 |
| .xlsx / .pptx | 支持 | **不支持** | markitdown 胜 |

**决定:Office/HTML 主力用 markitdown**(引擎 venv 内 pip 安装);pandoc 留作 EPUB 与交叉验证。
markitdown 依赖缺失时转换器报可读原因(见 `converters/text.py`)。