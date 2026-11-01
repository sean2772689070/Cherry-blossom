function OCR() {
  const [busy, setBusy] = useState(true);
  const [text, setText] = useState('');
  const [error, setError] = useState('');
  const [run, setRun] = useState(0);
  useEffect(() => {
    let active = true;
    setBusy(true); setText(''); setError('');
    const work = invokeNative({ operation: 'ocr' });
    work.promise.then(output => {
      if (!active) return;
      setText(output.text);
    }).catch(error => {
      if (!active) return;
      setError(error.message);
    }).finally(() => { if (active) setBusy(false); });
    return () => { active = false; work.cancel(); };
  }, [run]);
  return h(Form, {
    navigationTitle: '离线图片文字识别', isLoading: busy,
    actions: h(ActionPanel, null,
      ...resultActions(text),
      h(Action, { title: '识别另一张剪贴板图片', shortcut: { modifiers: ['cmd'], key: 'r' }, onAction: () => setRun(v => v + 1) }),
      h(Action, { title: '翻译识别结果', shortcut: { modifiers: ['cmd'], key: 't' }, onAction: async () => {
        if (!text) return errorToast(new Error('请先识别文字。'));
        await launchCommand({ name: 'translate', extensionName: 'tinycast-dual-translate', ownerOrAuthorName: 'sean', type: LaunchType.UserInitiated, context: { text } });
      } })
    )
  }, error && h(Form.Description, { title: '提示', text: error }),
  h(Form.TextArea, { id: 'text', title: '文字', autoFocus: true, value: text, onChange: setText,
    placeholder: busy ? '正在识别…' : '先 Alt+E 截图，再到这里识别。Cmd+T 翻译识别结果。' }));
}
module.exports = { default: OCR };
