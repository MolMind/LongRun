(() => {
  const particleField = document.querySelector('.particle-field');
  if (particleField) {
    const particles = [
      [7, 13, 2, 0.12], [18, 31, 3, 0.28], [28, 17, 2, 0.43], [39, 54, 3, 0.18],
      [49, 23, 2, 0.35], [61, 67, 3, 0.09], [72, 12, 2, 0.24], [83, 39, 3, 0.5],
      [93, 24, 2, 0.17], [12, 76, 3, 0.32], [25, 88, 2, 0.04], [45, 82, 3, 0.39],
      [66, 91, 2, 0.21], [78, 76, 3, 0.14], [89, 62, 2, 0.46], [97, 84, 3, 0.3],
      [34, 39, 2, 0.53], [56, 42, 3, 0.2], [4, 57, 2, 0.37], [86, 8, 3, 0.11]
    ];
    particles.forEach(([left, top, size, delay], index) => {
      const particle = document.createElement('span');
      particle.className = 'particle';
      particle.style.left = `${left}%`;
      particle.style.top = `${top}%`;
      particle.style.width = `${size}px`;
      particle.style.height = `${size}px`;
      particle.style.animationDelay = `-${delay}s`;
      particle.style.animationDuration = `${12 + (index % 5) * 2}s`;
      particleField.appendChild(particle);
    });
  }

  const flow = document.querySelector('[data-demo-flow]');
  const flowVideo = flow ? flow.querySelector('video') : null;
  if (flowVideo) flowVideo.addEventListener('error', () => flow.classList.add('is-fallback'), { once: true });
  const slides = document.querySelectorAll('[data-surface]');
  const tabs = document.querySelectorAll('[data-demo-tab]');
  const fill = document.querySelector('.demo-progress-fill');
  const caption = document.querySelector('[data-demo-caption]');
  const title = document.querySelector('[data-demo-title]');
  const description = document.querySelector('[data-demo-description]');
  const status = document.querySelector('[data-demo-status]');
  const small = document.querySelector('[data-demo-small]');
  const promoCard = document.querySelector('[data-promo-card]');
  const index = document.querySelector('.demo-index');
  if (!tabs.length) return;

  const english = document.documentElement.lang === 'en';
  const copy = english ? [
    { tab: 'mac', caption: 'Mac Guard Overview', title: 'Start from the menu bar.', description: 'See guard sessions, quota rings, and the account that is waiting.', status: 'Guarding', small: 'Quota will be checked in the next available window' },
    { tab: 'mac', caption: 'Mac Account Pools', title: 'Give quota a shape.', description: 'Move account cards between pools and keep each task in its own lane.', status: 'Pool ready', small: 'Accounts and tasks keep their boundaries' },
    { tab: 'phone', caption: 'iPhone Pairing Entry', title: 'Take the view with you.', description: 'Scan the Mac QR code to check devices, sessions, and pending items.', status: 'Paired view', small: 'The Mac remains the source of truth' }
  ] : [
    { tab: 'mac', caption: 'Mac 守护概览', title: '从菜单栏开始。', description: '一眼看见守护任务、额度环和正在等待的账号。', status: '守护中', small: '额度复查将在下一次窗口进行' },
    { tab: 'mac', caption: 'Mac 账号资源池', title: '让额度有自己的秩序。', description: '拖动账号卡片调整资源池，让每条任务保持清楚边界。', status: '资源池就绪', small: '账号和任务各自保留使用范围' },
    { tab: 'phone', caption: 'iPhone 配对入口', title: '把查看带在身边。', description: '扫描 Mac 二维码，查看设备、会话和待处理事项。', status: '配对视图', small: 'Mac 仍然是唯一的来源和写回端' }
  ];
  let current = 0;
  let timer;

  function render(next) {
    current = (next + copy.length) % copy.length;
    const item = copy[current];
    slides.forEach((slide) => slide.classList.toggle('is-active', slide.dataset.surface === (current === 0 ? 'mac-overview' : current === 1 ? 'mac-pools' : 'phone')));
    tabs.forEach((tab) => {
      const active = tab.dataset.demoTab === item.tab;
      tab.classList.toggle('is-active', active);
      tab.setAttribute('aria-selected', String(active));
    });
    if (fill) fill.style.width = `${((current + 1) / copy.length) * 100}%`;
    if (caption) caption.textContent = item.caption;
    if (title) title.textContent = item.title;
    if (description) description.textContent = item.description;
    if (status) status.textContent = item.status;
    if (small) small.textContent = item.small;
    if (promoCard) promoCard.classList.toggle('is-visible', current === 0);
    if (index) index.textContent = `0${current + 1} / 0${copy.length}`;
  }

  function play() {
    window.clearInterval(timer);
    timer = window.setInterval(() => render(current + 1), 4800);
  }

  tabs.forEach((tab) => tab.addEventListener('click', () => {
    const target = tab.dataset.demoTab === 'phone' ? 2 : current === 2 ? 0 : current === 0 ? 1 : 0;
    render(target);
    play();
  }));

  render(0);
  if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
    if (flow) flow.classList.add('is-fallback');
  } else {
    play();
  }
})();
