import { useLayoutEffect, useRef, useState } from 'react';

const ACTIVE_CHILD = '.active,[aria-pressed="true"],[aria-selected="true"],[aria-current="page"]';

/**
 * Publishes the active child's box as CSS variables on the container, so a
 * `.sliding-tabs::before` pill can glide between tabs instead of jumping.
 */
export function useSlidingIndicator<T extends HTMLElement>(activeKey: unknown) {
  const ref = useRef<T>(null);
  useLayoutEffect(() => {
    const container = ref.current;
    if (!container) return;
    const place = () => {
      const active = Array.from(container.children).find(child => child.matches(ACTIVE_CHILD)) as HTMLElement | undefined;
      if (!active) { container.style.setProperty('--indicator-opacity', '0'); return; }
      container.style.setProperty('--indicator-x', `${active.offsetLeft}px`);
      container.style.setProperty('--indicator-y', `${active.offsetTop}px`);
      container.style.setProperty('--indicator-w', `${active.offsetWidth}px`);
      container.style.setProperty('--indicator-h', `${active.offsetHeight}px`);
      container.style.setProperty('--indicator-opacity', '1');
    };
    place();
    // Enable the glide only after the first placement so the pill never flies in from 0,0.
    const frame = requestAnimationFrame(() => container.setAttribute('data-indicator-ready', ''));
    if (typeof ResizeObserver === 'undefined') return () => cancelAnimationFrame(frame);
    const observer = new ResizeObserver(place);
    observer.observe(container);
    Array.from(container.children).forEach(child => observer.observe(child));
    return () => { cancelAnimationFrame(frame); observer.disconnect(); };
  }, [activeKey]);
  return ref;
}

/**
 * True for a short window after `key` changes. Entrance animations are scoped
 * to this window, so a WebView that never ticks the animation still ends up
 * showing the final, fully visible state once the class is removed.
 */
export function useTransientFlag(key: string, duration = 1100) {
  const [active, setActive] = useState(true);
  useLayoutEffect(() => {
    setActive(true);
    const timer = window.setTimeout(() => setActive(false), duration);
    return () => window.clearTimeout(timer);
  }, [key, duration]);
  return active;
}

/** True when reduced motion is requested via OS settings or `.motion-off`. */
export function isReducedMotion(): boolean {
  if (typeof window === 'undefined' || typeof document === 'undefined') return true;
  if (document.querySelector('.motion-off')) return true;
  return Boolean(window.matchMedia?.('(prefers-reduced-motion: reduce)').matches);
}

/**
 * Publishes pointer coordinates (`--mx`/`--my` on the container, `--rx`/`--ry`
 * on matching child elements) to drive radial spotlight & halftone reveals.
 */
export function updateContainerSpotlight(
  container: HTMLElement,
  selector: string,
  clientX: number,
  clientY: number,
): void {
  if (isReducedMotion() || !Number.isFinite(clientX) || !Number.isFinite(clientY)) return;
  const hostRect = container.getBoundingClientRect();
  container.style.setProperty('--mx', `${clientX - hostRect.left}px`);
  container.style.setProperty('--my', `${clientY - hostRect.top}px`);
  const targets = container.querySelectorAll<HTMLElement>(selector);
  for (const el of targets) {
    const rect = el.getBoundingClientRect();
    el.style.setProperty('--rx', `${clientX - rect.left}px`);
    el.style.setProperty('--ry', `${clientY - rect.top}px`);
  }
}

/** Resets radial spotlight CSS variables when the pointer leaves the container. */
export function resetContainerSpotlight(container: HTMLElement, selector: string): void {
  container.style.setProperty('--mx', '-999px');
  container.style.setProperty('--my', '-999px');
  const targets = container.querySelectorAll<HTMLElement>(selector);
  for (const el of targets) {
    el.style.setProperty('--rx', '-999px');
    el.style.setProperty('--ry', '-999px');
  }
}
