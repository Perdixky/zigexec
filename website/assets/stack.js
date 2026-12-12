// Pointer coordinates stay relative to the fixed stage, not its moving children.
const stage = document.querySelector('.stack');
const toggle = stage.querySelector('button');
const motion = matchMedia('(prefers-reduced-motion: no-preference)');
let x = 0, y = 0, goalX = 0, goalY = 0;
let frame, lastTime;

function paint(time) {
  const elapsed = Math.max(0, Math.min(time - lastTime, 48));
  lastTime = time;
  const follow = 1 - Math.exp(-elapsed / 90);
  // Keep the open stack close to its labels, easing into the new viewing angle.
  const range = toggle.getAttribute('aria-expanded') === 'true' ? .4 : 1;
  const targetX = goalX * range;
  const targetY = goalY * range;
  x += (targetX - x) * follow;
  y += (targetY - y) * follow;
  const moving = Math.abs(x - targetX) + Math.abs(y - targetY) > .001;
  if (!moving) {
    x = targetX;
    y = targetY;
  }
  stage.style.setProperty('--x', x.toFixed(4));
  stage.style.setProperty('--y', y.toFixed(4));
  frame = moving ? requestAnimationFrame(paint) : null;
}

function aim(nextX, nextY) {
  goalX = nextX;
  goalY = nextY;
  if (frame == null) {
    lastTime = performance.now();
    frame = requestAnimationFrame(paint);
  }
}

function reset() {
  stage.classList.remove('tracking');
  aim(0, 0);
}

toggle.disabled = false;
stage.addEventListener('pointermove', event => {
  if (!motion.matches || event.pointerType === 'touch') return;
  const bounds = stage.getBoundingClientRect();
  stage.classList.add('tracking');
  aim(2 * (event.clientX - bounds.left) / bounds.width - 1,
      2 * (event.clientY - bounds.top) / bounds.height - 1);
});
stage.addEventListener('pointerleave', reset);
stage.addEventListener('pointercancel', reset);
window.addEventListener('blur', reset);
motion.addEventListener('change', reset);
toggle.addEventListener('click', () => {
  const open = toggle.getAttribute('aria-expanded') !== 'true';
  toggle.setAttribute('aria-expanded', String(open));
  stage.querySelector('.legend').setAttribute('aria-hidden', String(!open));
  if (motion.matches) aim(goalX, goalY);
});
