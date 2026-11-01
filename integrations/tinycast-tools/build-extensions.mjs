import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.dirname(fileURLToPath(import.meta.url));
const out = process.argv[2] || path.join(root, 'dist');
const common = fs.readFileSync(path.join(root, 'extensions/common.cjs'), 'utf8');
const packages = [
  { folder: 'dual-translate', name: 'tinycast-dual-translate', title: '双引擎翻译', description: 'DeepSeek V4.1 Flash 与苹果本机翻译', commands: [
    { name: 'translate', title: '双引擎翻译', subtitle: 'DeepSeek / 苹果本机翻译', mode: 'view', keywords: ['翻译', 'translate', 'ds', 'apple'] },
    { name: 'apple-setup', title: '苹果翻译语言设置', mode: 'no-view', keywords: ['离线', '语言包', '安装苹果翻译语言包'] }
  ] },
  { folder: 'local-toolkit', name: 'tinycast-local-toolkit', title: '本机效率工具', description: '离线 OCR、JSON、Base64、URL 和文本清理', commands: [
    { name: 'ocr', title: '图片文字识别 OCR', mode: 'view', keywords: ['OCR', '文字', '截图', '识别'] },
    { name: 'text-tools', title: '本机文本工具箱', mode: 'view', keywords: ['json', 'base64', 'url', '格式化', '去重', '字数'] }
  ] }
];
for (const pkg of packages) {
  const dir = path.join(out, pkg.name);
  fs.mkdirSync(path.join(dir, 'assets'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'package.json'), JSON.stringify({
    name: pkg.name, title: pkg.title, description: pkg.description, author: 'sean', version: '1.1.1', license: 'MIT',
    icon: 'icon.png', platforms: ['macOS'], categories: ['Productivity'], commands: pkg.commands
  }, null, 2) + '\n');
  const helper = process.env.TINYCAST_HELPER || path.join(root, 'build/TinycastTools');
  if (!fs.existsSync(helper)) throw new Error('先编译 native/TinycastTools.swift 到 build/TinycastTools，或设置 TINYCAST_HELPER。');
  fs.copyFileSync(helper, path.join(dir, 'assets/TinycastTools'));
  fs.chmodSync(path.join(dir, 'assets/TinycastTools'), 0o755);
  for (const command of pkg.commands) {
    const source = fs.readFileSync(path.join(root, 'extensions', pkg.folder, command.name + '.cjs'), 'utf8');
    const extra = command.name === 'text-tools' ? fs.readFileSync(path.join(root, 'extensions/local-toolkit/transform.cjs'), 'utf8') : '';
    fs.writeFileSync(path.join(dir, command.name + '.js'), common + '\n' + extra + '\n' + source);
  }
}
console.log(`Built ${packages.length} extensions in ${out}`);
