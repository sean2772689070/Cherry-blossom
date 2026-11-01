function TextTools() {
  const [text, setText] = useState('');
  const [operation, setOperation] = useState('json-pretty');
  const [result, setResult] = useState('');
  const [error, setError] = useState('');
  const operations = [
    ['json-pretty', 'JSON 格式化 / 校验'], ['json-minify', 'JSON 压缩'],
    ['base64-encode', 'Base64 编码（UTF-8）'], ['base64-decode', 'Base64 解码（UTF-8）'],
    ['url-encode', 'URL 参数编码'], ['url-decode', 'URL 参数解码'],
    ['trim-lines', '去除每行首尾空白'], ['dedupe-lines', '按行去重（保持顺序）'],
    ['remove-empty-lines', '删除空行'], ['upper', '转大写'], ['lower', '转小写'], ['count', '中英文字数统计']
  ];
  useEffect(() => {
    let active = true;
    Promise.all([initialText(), LocalStorage.getItem('operation')]).then(([input, saved]) => {
      if (!active) return;
      setText(input.text);
      if (operations.some(([value]) => value === saved)) setOperation(saved);
    }).catch(() => {});
    return () => { active = false; };
  }, []);
  useEffect(() => {
    setResult(''); setError('');
    if (!text) return;
    const timer = setTimeout(() => {
      try { setResult(transformText(operation, text)); }
      catch (failure) { setError(failure.message); }
    }, 150);
    return () => clearTimeout(timer);
  }, [text, operation]);
  return h(Form, {
    navigationTitle: '文本工具',
    actions: h(ActionPanel, null,
      ...resultActions(result),
      h(Action, { title: '粘贴文本', shortcut: { modifiers: ['cmd'], key: 'r' }, onAction: async () => {
        const input = await Clipboard.readText().catch(() => ''); setText(input || '');
      } }),
      h(Action, { title: '清空原文', shortcut: { modifiers: ['cmd'], key: 'l' }, onAction: () => setText('') })
    )
  },
  h(Form.TextArea, { id: 'source', title: '原文', autoFocus: true, value: text, onChange: setText, placeholder: '粘贴文字，自动处理' }),
  h(Form.Dropdown, { id: 'operation', title: '操作', value: operation, onChange: value => {
    setOperation(value); LocalStorage.setItem('operation', value).catch(() => {});
  } }, ...operations.map(([value, title]) => h(Form.Dropdown.Item, { key: value, value, title }))),
  error && h(Form.Description, { title: '提示', text: error }),
  h(Form.TextArea, { id: 'result', title: '结果', value: result, onChange: setResult, placeholder: error ? '修正原文后会自动重试' : '结果自动显示' }));
}
module.exports = { default: TextTools };
