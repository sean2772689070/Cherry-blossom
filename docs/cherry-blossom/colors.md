# 樱花主题颜色验证

| 角色 | 原色 | 新色（浅 / 深） | 原因 |
|---|---|---|---|
| 强调 | #242426 / #ECECEE | #A23B64 / #F0A6BF | 浅底使用深樱粉保证文字可读，深底使用柔粉 |
| 画布 | #FFFFFF / #1C1C1E | #FFFCFD / #20191D | 接近白与暗色的低彩度樱色背景 |
| 卡片 | #F5F5F7 / #252527 | #FBF1F5 / #2D2228 | 同色相低彩度层级 |
| 选中 | #E9E9ED / #343438 | #F3DFE8 / #432D38 | 提供选择层级，不依赖饱和背景 |

sRGB 转为 OKLCH 记录；原生 AppKit 使用相同 sRGB 值，避免增加运行时颜色库。

- light accent / canvas：6.16:1，达到普通文字 AA。
- light accent / surface：5.68:1，达到普通文字 AA。
- light accent / inset：4.94:1，达到普通文字 AA。
- light accent / inverse：6.28:1，达到普通文字 AA。
- dark accent / canvas：8.96:1，达到普通文字 AA。
- dark accent / surface：7.96:1，达到普通文字 AA。
- dark accent / inset：6.53:1，达到普通文字 AA。
- dark accent / inverse：8.93:1，达到普通文字 AA。
