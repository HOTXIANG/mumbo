import { useCallback, useEffect, useLayoutEffect, useState } from "preact/hooks";
import { computeScrollEdgeOpacities } from "./imessage.ts";

export interface ScrollEdgeState {
  topEdgeOpacity: number;
  bottomEdgeOpacity: number;
  hasOverflow: boolean;
}

const ZERO_EDGES: ScrollEdgeState = {
  topEdgeOpacity: 0,
  bottomEdgeOpacity: 0,
  hasOverflow: false,
};

/**
 * Tracks dynamic top/bottom soft scroll-edge blur opacities strictly gated by
 * scroll position (`0` at exact top/bottom edge) and `hasContent` empty state.
 */
export function useScrollEdges(
  ref: { readonly current: HTMLElement | null },
  options: {
    hasContent?: boolean;
    deps?: readonly unknown[];
  } = {},
): { edges: ScrollEdgeState; updateScrollEdges: () => void } {
  const hasContent = options.hasContent ?? true;
  const [edges, setEdges] = useState<ScrollEdgeState>(ZERO_EDGES);

  const updateScrollEdges = useCallback(() => {
    const el = ref.current;
    if (!el || !hasContent) {
      setEdges((prev) =>
        prev.topEdgeOpacity === 0 && prev.bottomEdgeOpacity === 0 && !prev.hasOverflow
          ? prev
          : ZERO_EDGES,
      );
      return;
    }
    const next = computeScrollEdgeOpacities({
      scrollTop: el.scrollTop,
      scrollHeight: el.scrollHeight,
      clientHeight: el.clientHeight,
      hasContent,
    });
    setEdges((prev) =>
      prev.topEdgeOpacity === next.topEdgeOpacity &&
      prev.bottomEdgeOpacity === next.bottomEdgeOpacity &&
      prev.hasOverflow === next.hasOverflow
        ? prev
        : next,
    );
  }, [ref, hasContent]);

  useLayoutEffect(() => {
    updateScrollEdges();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [updateScrollEdges, ...(options.deps ?? [])]);

  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    const onScroll = () => updateScrollEdges();
    el.addEventListener("scroll", onScroll, { passive: true });
    let observer: ResizeObserver | null = null;
    if (typeof ResizeObserver !== "undefined") {
      observer = new ResizeObserver(() => updateScrollEdges());
      observer.observe(el);
      if (el.firstElementChild) {
        observer.observe(el.firstElementChild);
      }
    }
    const onResize = () => updateScrollEdges();
    if (typeof window !== "undefined") {
      window.addEventListener("resize", onResize);
    }
    return () => {
      el.removeEventListener("scroll", onScroll);
      observer?.disconnect();
      if (typeof window !== "undefined") {
        window.removeEventListener("resize", onResize);
      }
    };
  }, [ref, updateScrollEdges, hasContent]);

  return { edges, updateScrollEdges };
}

export function ScrollEdgeOverlays({
  edges,
  topOffsetPx = 0,
  bottomOffsetPx = 0,
}: {
  edges: ScrollEdgeState;
  topOffsetPx?: number;
  bottomOffsetPx?: number;
}) {
  return (
    <>
      <div
        class="scroll-edge-overlay top"
        aria-hidden="true"
        data-edge-opacity={String(edges.topEdgeOpacity)}
        data-glass-surface="static-chrome"
        data-glass-role="scroll-edge"
        style={{
          opacity: edges.topEdgeOpacity,
          ...(topOffsetPx > 0 ? { top: `${topOffsetPx}px` } : {}),
        }}
      />
      <div
        class="scroll-edge-overlay bottom"
        aria-hidden="true"
        data-edge-opacity={String(edges.bottomEdgeOpacity)}
        data-glass-surface="static-chrome"
        data-glass-role="scroll-edge"
        style={{
          opacity: edges.bottomEdgeOpacity,
          ...(bottomOffsetPx > 0 ? { bottom: `${bottomOffsetPx}px` } : {}),
        }}
      />
    </>
  );
}
