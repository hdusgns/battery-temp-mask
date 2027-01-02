let seq = 0;
export const hasKsu = typeof ksu !== 'undefined' && ksu && typeof ksu.exec === 'function';

export function sh(command) {
  if (!hasKsu) return Promise.resolve({ errno: 0, stdout: '', stderr: '' });
  return new Promise((resolve) => {
    const cb = `__ksu_cb_${Date.now()}_${seq++}`;
    let done = false;
    let timer = 0;
    const finish = (value) => {
      if (done) return;
      done = true;
      if (timer) clearTimeout(timer);
      delete window[cb];
      resolve(value);
    };
    window[cb] = (errno, stdout, stderr) => {
      finish({ errno: Number(errno), stdout: stdout || '', stderr: stderr || '' });
    };
    timer = setTimeout(() => finish({ errno: -2, stdout: '', stderr: 'timeout' }), 8000);
    try {
      ksu.exec(command, '{}', cb);
    } catch (e) {
      finish({ errno: -1, stdout: '', stderr: String(e) });
    }
  });
}

export function toast(message) {
  if (hasKsu) {
    try { ksu.toast(String(message)); return; } catch (e) { /* old manager */ }
  }
  console.log('toast:', message);
}