function transformText(operation, input) {
  switch (operation) {
    case 'json-pretty': return JSON.stringify(JSON.parse(input), null, 2);
    case 'json-minify': return JSON.stringify(JSON.parse(input));
    case 'base64-encode': return Buffer.from(input, 'utf8').toString('base64');
    case 'base64-decode': {
      const value = input.replace(/\s/g, '');
      if (!/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}(?:==)?|[A-Za-z0-9+/]{3}=?)?$/.test(value)) throw new Error('不是有效的 Base64 文本。');
      const decoded = Buffer.from(value, 'base64');
      const text = decoded.toString('utf8');
      if (!Buffer.from(text, 'utf8').equals(decoded)) throw new Error('解码内容不是 UTF-8 文本。');
      return text;
    }
    case 'url-encode': return encodeURIComponent(input);
    case 'url-decode': return decodeURIComponent(input);
    case 'trim-lines': return input.split(/\r?\n/).map(line => line.trim()).join('\n').trim();
    case 'dedupe-lines': return Array.from(new Set(input.split(/\r?\n/))).join('\n');
    case 'remove-empty-lines': return input.split(/\r?\n/).filter(line => line.trim()).join('\n');
    case 'upper': return input.toUpperCase();
    case 'lower': return input.toLowerCase();
    case 'count': return `字符（含空格）：${Array.from(input).length}\n字符（不含空白）：${Array.from(input.replace(/\s/gu, '')).length}\n行数：${input ? input.split(/\r?\n/).length : 0}\n中文汉字：${(input.match(/\p{Script=Han}/gu) || []).length}\n英文单词：${(input.match(/[A-Za-z]+(?:['’-][A-Za-z]+)*/g) || []).length}`;
    default: throw new Error('未知文本操作。');
  }
}
