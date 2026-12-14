const zh = document.documentElement.lang === 'zh-CN';
const t = (en, cn) => zh ? cn : en;
const notice = document.querySelector('#notice');
let timeout;

for (const button of document.querySelectorAll('[data-copy]')) {
  button.hidden = false;
  button.addEventListener('click', async () => {
    const code = button.closest('.snippet').querySelector('code');
    try {
      await navigator.clipboard.writeText(code.textContent);
      notice.textContent = t('Code copied', '代码已复制');
    } catch {
      const range = document.createRange();
      range.selectNodeContents(code);
      const selection = window.getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
      notice.textContent = t('Code selected. Copy it manually.', '已选中代码，请手动复制。');
    }
    clearTimeout(timeout);
    timeout = setTimeout(() => notice.textContent = '', 2300);
  });
}

const picker = document.querySelector('.picker');
if (picker) {
  const samples = [...document.querySelectorAll('.sample')];
  let active = 0;
  const buttons = samples.map((sample, index) => {
    const button = document.createElement('button');
    button.textContent = sample.querySelector('h3').textContent;
    button.addEventListener('click', () => {
      if (index === active) return;
      picker.dataset.animated = '';
      select(index);
    });
    picker.append(button);
    return button;
  });
  function positionMarker() {
    const button = buttons[active];
    picker.style.setProperty('--marker-x', `${button.offsetLeft}px`);
    picker.style.setProperty('--marker-width', `${button.offsetWidth}px`);
  }
  function select(index) {
    active = index;
    samples.forEach((sample, i) => {
      sample.toggleAttribute('inert', i !== active);
      sample.toggleAttribute('data-before', i < active);
      buttons[i].setAttribute('aria-pressed', String(i === active));
    });
    positionMarker();
  }
  picker.hidden = false;
  select(0);
  // Font loading and responsive spacing can both move the selected label.
  const observer = new ResizeObserver(positionMarker);
  observer.observe(picker);
  buttons.forEach(button => observer.observe(button));
}

const chapters = document.querySelector('#chapters');
if (chapters) {
  const disclose = document.querySelector('.disclose');
  const mobile = window.matchMedia('(max-width: 48rem)');
  function toggle(open) {
    chapters.inert = !open;
    disclose.setAttribute('aria-expanded', String(open));
  }
  function fit() {
    disclose.hidden = !mobile.matches;
    toggle(!mobile.matches);
  }
  fit();
  mobile.addEventListener('change', fit);
  disclose.addEventListener('click', () => toggle(chapters.inert));
}

const dialog = document.querySelector('dialog');
if (dialog?.showModal) {
  const find = document.querySelector('.find');
  const term = document.querySelector('#term');
  const status = dialog.querySelector('[role=status]');
  const matches = document.querySelector('#matches');
  const base = document.body.dataset.base;
  let index;

  // Keep the dialog modal through its short fade on engines that cannot
  // transition the top layer. Native close still restores keyboard focus.
  if (!CSS.supports('overlay', 'auto')) {
    async function dismiss(event) {
      event.preventDefault();
      if (dialog.hasAttribute('data-closing')) return;
      dialog.setAttribute('data-closing', '');
      await Promise.allSettled(dialog.getAnimations().map(animation => animation.finished));
      dialog.close();
      dialog.removeAttribute('data-closing');
    }
    dialog.addEventListener('cancel', dismiss);
    dialog.querySelector('form').addEventListener('submit', dismiss);
  }

  function search() {
    if (!index) return;
    const query = term.value.trim().toLowerCase();
    const terms = query.split(/\s+/);
    const ranking = item => {
      if (!query) return item.heading ? 0 : 1;
      const title = (item.page + ' ' + item.heading).toLowerCase();
      const text = item.text.toLowerCase();
      if (title.includes(query)) return 3;
      if (text.includes(query)) return 2;
      return terms.every(word => (title + ' ' + text).includes(word)) ? 1 : 0;
    };
    const results = index.map(item => [ranking(item), item])
      .filter(([score]) => score).sort(([a], [b]) => b - a);
    status.textContent = results.length
      ? t('Results · ', '搜索结果 · ') + results.length
      : t('No results. Try a method name.', '没有匹配项，请尝试方法名。');
    matches.replaceChildren(...results.map(([, item]) => {
      const link = document.createElement('a');
      link.href = base + item.url;
      link.textContent = [item.page, item.heading].filter(Boolean).join('  /  ');
      return link;
    }));
    matches.scrollTop = 0;
  }

  async function openSearch() {
    dialog.showModal();
    term.select();
    if (!index) {
      try {
        const response = await fetch(base + 'search.json');
        if (!response.ok) throw Error();
        index = await response.json();
      } catch {
        status.textContent = t('Search unavailable. Use the chapter list.', '搜索暂不可用，请使用章节目录。');
        return;
      }
    }
    search();
  }

  find.hidden = false;
  if (!/Mac|iPhone|iPad/.test(navigator.platform)) find.querySelector('kbd').textContent = 'Ctrl K';
  find.addEventListener('click', openSearch);
  term.addEventListener('input', search);
  term.addEventListener('keydown', event => {
    if (event.key === 'Enter' && !event.isComposing) matches.querySelector('a')?.click();
  });
  matches.addEventListener('click', event => {
    if (event.target.closest('a')) dialog.close();
  });
  document.addEventListener('keydown', event => {
    if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k') {
      event.preventDefault();
      if (!dialog.open) openSearch();
    }
  });
}
