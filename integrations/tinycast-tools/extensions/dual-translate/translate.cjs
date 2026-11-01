function Translate(props = {}) {
  const [text, setText] = useState(props.launchContext?.text || '');
  const [engine, setEngine] = useState('ds');
  const [target, setTarget] = useState('auto');
  const [result, setResult] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const [ready, setReady] = useState(false);
  const [languagesOpen, setLanguagesOpen] = useState(false);
  const [retry, setRetry] = useState(0);
  const generation = useRef(0);
  const task = useRef(null);
  const cache = useRef(new Map());
  const force = useRef(false);
  const targets = [
    ['auto', '自动中英互译'], ['zh-Hans', '简体中文'], ['en', '英语'], ['ja', '日语'],
    ['ko', '韩语'], ['fr', '法语'], ['de', '德语'], ['es', '西班牙语']
  ];

  useEffect(() => {
    let active = true;
    Promise.all([
      props.launchContext?.text ? Promise.resolve({ text: props.launchContext.text }) : initialText({ clipboard: false }),
      LocalStorage.getItem('engine'), LocalStorage.getItem('target')
    ]).then(([input, savedEngine, savedTarget]) => {
      if (!active) return;
      setText(input.text);
      if (savedEngine === 'ds' || savedEngine === 'apple') setEngine(savedEngine);
      if (targets.some(([value]) => value === savedTarget)) setTarget(savedTarget);
      setReady(true);
    }).catch(() => { if (active) setReady(true); });
    return () => { active = false; generation.current++; task.current?.cancel(); };
  }, []);

  function edit(setter, value) {
    generation.current++;
    task.current?.cancel(); task.current = null;
    setBusy(false); setResult(''); setError(''); setter(value);
  }

  useEffect(() => {
    if (!ready) return;
    const id = ++generation.current;
    const source = text.trim();
    setResult(''); setError(''); setBusy(false);
    if (!source) return;
    if (source.length > 60000) { setError('文字太长，请分段翻译（每次最多 6 万字）。'); return; }
    const key = JSON.stringify([engine, target, source]);
    const forced = force.current;
    force.current = false;
    if (!forced && cache.current.has(key)) { setResult(cache.current.get(key)); return; }
    let work;
    const timer = setTimeout(async () => {
      if (id !== generation.current) return;
      setBusy(true);
      work = invokeNative({ operation: 'translate', text: source, engine, target });
      task.current = work;
      try {
        const output = await work.promise;
        if (id !== generation.current) return;
        cache.current.set(key, output.text);
        if (cache.current.size > 12) cache.current.delete(cache.current.keys().next().value);
        setResult(output.text);
      } catch (failure) {
        if (id === generation.current) setError(failure.message);
      } finally {
        if (id === generation.current) { setBusy(false); task.current = null; }
      }
    }, forced ? 0 : 650);
    return () => { clearTimeout(timer); generation.current++; work?.cancel(); };
  }, [ready, text, engine, target, retry]);

  async function paste() {
    const input = await Clipboard.readText().catch(() => '');
    if (!input?.trim()) { setError('剪贴板没有文字，请直接输入。'); return; }
    if (input === text) return;
    edit(setText, input);
  }

  function chooseEngine(value) {
    if (value === engine) return;
    edit(setEngine, value);
    LocalStorage.setItem('engine', value).catch(() => {});
  }

  const targetTitle = targets.find(([value]) => value === target)?.[1] || targets[0][1];
  const actions = [
    ...resultActions(result),
    h(Action, { key: 'paste-source', title: '粘贴并翻译', shortcut: { modifiers: ['cmd'], key: 'r' }, onAction: paste }),
    h(Action, { key: 'retry', title: '立即翻译 / 重试', shortcut: { modifiers: ['cmd', 'shift'], key: 'return' }, onAction: () => {
      if (text.trim()) { generation.current++; task.current?.cancel(); force.current = true; setRetry(value => value + 1); }
      else paste();
    } }),
    h(Action, { key: 'engine', title: engine === 'ds' ? '切换到苹果翻译' : '切换到 DeepSeek', shortcut: { modifiers: ['cmd'], key: 'e' }, onAction: () => chooseEngine(engine === 'ds' ? 'apple' : 'ds') }),
    h(Action, { key: 'language', title: languagesOpen ? '收起目标语言' : '更换目标语言…', onAction: () => setLanguagesOpen(value => !value) }),
    h(Action, { key: 'clear', title: '清空原文', shortcut: { modifiers: ['cmd'], key: 'l' }, onAction: () => edit(setText, '') }),
    h(Action, { key: 'languages', title: '下载苹果离线语言包…', onAction: () => open('x-apple.systempreferences:com.apple.Localization-Settings.extension') })
  ];

  return h(Form, {
    navigationTitle: '翻译', isLoading: busy || !ready,
    actions: h(ActionPanel, null, ...actions)
  },
  h(Form.TextArea, { id: 'source', title: '原文', autoFocus: true, value: text,
    onChange: value => { if (value !== text) edit(setText, value); }, placeholder: '输入或粘贴文字，稍停即译' }),
  h(Form.Dropdown, { id: 'engine', title: '引擎', value: engine, onChange: chooseEngine },
    h(Form.Dropdown.Item, { value: 'ds', title: 'DeepSeek · ' + targetTitle }),
    h(Form.Dropdown.Item, { value: 'apple', title: '苹果本机 · ' + targetTitle })),
  languagesOpen && h(Form.Dropdown, { id: 'target', title: '译成', value: target, onChange: value => {
    if (value === target) return;
    edit(setTarget, value); setLanguagesOpen(false);
    LocalStorage.setItem('target', value).catch(() => {});
  } }, ...targets.map(([value, title]) => h(Form.Dropdown.Item, { key: value, value, title }))),
  error && h(Form.Description, { title: '提示', text: error }),
  h(Form.TextArea, { id: 'translation', title: '译文', value: result, onChange: setResult,
    placeholder: busy ? '正在翻译…' : error ? '可切换引擎，或从操作菜单重试' : '译文会自动显示在这里' }));
}
module.exports = { default: Translate };
