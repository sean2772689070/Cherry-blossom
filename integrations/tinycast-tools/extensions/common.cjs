const React = require('react');
const { useState, useEffect, useRef } = React;
const h = React.createElement;
const {
  Form, Action, ActionPanel, Detail, Clipboard, LocalStorage, Toast, Icon,
  showToast, getSelectedText, environment, open, useNavigation, LaunchType, launchCommand
} = require('@raycast/api');
const { spawn, execFile } = require('child_process');
const { Buffer } = require('buffer');
const path = require('path');
const HELPER = path.join(environment.assetsPath, 'TinycastTools');

function invokeNative(input) {
  const child = spawn(HELPER, [], { timeout: 110000 });
  const promise = new Promise((resolve, reject) => {
    let output = '';
    let bytes = 0;
    child.stdout.on('data', data => {
      bytes += data.length;
      if (bytes > 2 * 1024 * 1024) {
        child.kill();
        reject(new Error('返回内容过长，请缩短输入后重试。'));
        return;
      }
      output += data.toString();
    });
    child.on('error', () => reject(new Error('本机翻译组件未能启动，请重新安装效率工具。')));
    child.on('close', () => {
      try {
        const value = JSON.parse(output);
        if (!value.ok) reject(new Error(value.error || '操作未完成。'));
        else resolve(value);
      } catch (error) { reject(error instanceof SyntaxError ? new Error('本机组件未能返回结果，请重试。') : error); }
    });
    child.stdin.end(JSON.stringify(input));
  });
  return { promise, cancel: () => child.kill() };
}

async function initialText({ clipboard = true } = {}) {
  try {
    const selected = await getSelectedText();
    if (selected && selected.trim()) return { text: selected, origin: '来自选中文字' };
  } catch (_) {}
  if (!clipboard) return { text: '', origin: '输入或粘贴文字' };
  const text = await Clipboard.readText().catch(() => '');
  return { text: text || '', origin: text ? '来自剪贴板文本' : '输入或粘贴文字' };
}

function errorToast(error) {
  return showToast({ style: Toast.Style.Failure, title: '操作未完成', message: error.message || String(error) });
}

function resultActions(result) {
  if (!result) return [];
  return [
    h(Action.CopyToClipboard, { key: 'copy', title: '复制结果', content: result, shortcut: { modifiers: ['cmd', 'shift'], key: 'y' } }),
    h(Action.Paste, { key: 'paste', title: '粘贴结果到当前应用', content: result, shortcut: { modifiers: ['cmd', 'shift'], key: 'v' } })
  ];
}
