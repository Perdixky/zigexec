// Measure the fixed stage so moving the layers can't move the target itself.
const stage = document.querySelector('.stack');
const toggle = stage.querySelector('button');
const legend = stage.querySelector('.legend');
const motion = matchMedia('(prefers-reduced-motion: no-preference)');
let pointer, override, frame, lastTime;
let x = 0, y = 0, reveal = 0;
let goalX = 0, goalY = 0, goalReveal = 0;

function render() {
  stage.style.setProperty('--x', x.toFixed(4));
  stage.style.setProperty('--y', y.toFixed(4));
  stage.style.setProperty('--reveal', reveal.toFixed(4));
  const expanded = reveal >= .64;
  if (expanded !== (toggle.getAttribute('aria-expanded') === 'true')) {
    toggle.setAttribute('aria-expanded', String(expanded));
    legend.setAttribute('aria-hidden', String(!expanded));
  }
}

function paint(time) {
  const elapsed = Math.max(0, Math.min(time - lastTime, 48));
  lastTime = time;
  const follow = 1 - Math.exp(-elapsed / 94);
  x += (goalX - x) * follow;
  y += (goalY - y) * follow;
  reveal += (goalReveal - reveal) * follow;
  const delta = Math.abs(x - goalX) + Math.abs(y - goalY) + Math.abs(reveal - goalReveal);
  if (delta < .001) {
    x = goalX;
    y = goalY;
    reveal = goalReveal;
    frame = null;
  } else {
    frame = requestAnimationFrame(paint);
  }
  render();
}

function aim(amount, dx = 0, dy = 0) {
  goalReveal = amount;
  goalX = dx * amount;
  goalY = dy * amount;
  if (!motion.matches) {
    cancelAnimationFrame(frame);
    frame = null;
    x = y = 0;
    reveal = amount;
    render();
  } else if (frame == null && (goalReveal !== reveal || goalX !== x || goalY !== y)) {
    lastTime = performance.now();
    frame = requestAnimationFrame(paint);
  }
}

function track() {
  if (!pointer) return;
  const bounds = stage.getBoundingClientRect();
  const dx = (pointer.x - bounds.left) / bounds.width - .5;
  const dy = (pointer.y - bounds.top) / bounds.height - .5;
  // A vertical strip keeps all three layers in reach once they separate.
  const distance = Math.hypot(dx, Math.max(0, Math.abs(dy) - .18) * 1.3);
  const t = Math.max(0, Math.min(1, (.68 - distance) / .42));
  if (!t) override = undefined;
  aim(override ?? t * t * (3 - 2 * t), dx, dy);
}

function reset(event) {
  if (event.pointerType === 'touch') return;
  pointer = override = undefined;
  aim(0);
}

toggle.disabled = false;
window.addEventListener('pointermove', event => {
  if (!motion.matches || event.pointerType === 'touch') return;
  pointer = { x: event.clientX, y: event.clientY };
  track();
});
window.addEventListener('scroll', track, { passive: true });
window.addEventListener('resize', track);
document.documentElement.addEventListener('pointerleave', reset);
window.addEventListener('pointercancel', reset);
window.addEventListener('blur', reset);
motion.addEventListener('change', reset);

// Touch and keyboard can always toggle the view. An explicit choice also
// takes precedence over hover until the pointer leaves the approach area.
toggle.addEventListener('click', () => {
  override = (override ?? reveal) >= .64 ? 0 : 1;
  aim(override);
});
window.addEventListener('keydown', event => {
  if (event.key === 'Escape' && goalReveal) {
    override = 0;
    aim(0);
  }
});
