import { useEffect, useRef, useState } from "preact/hooks";
import { IconMic, IconMicOff } from "./Icons.tsx";

interface FloatingPttButtonProps {
  pressed: boolean;
  disabled: boolean;
  onPressChange: (pressed: boolean) => void;
}

export function FloatingPttButton({
  pressed,
  disabled,
  onPressChange,
}: FloatingPttButtonProps) {
  const [pos, setPos] = useState({ right: 24, bottom: 76 });
  const dragRef = useRef<{
    pointerId: number;
    startX: number;
    startY: number;
    startRight: number;
    startBottom: number;
    moved: boolean;
  } | null>(null);

  useEffect(() => {
    const release = () => onPressChange(false);
    const onVisibility = () => {
      if (document.hidden) release();
    };
    window.addEventListener("blur", release);
    document.addEventListener("visibilitychange", onVisibility);
    return () => {
      window.removeEventListener("blur", release);
      document.removeEventListener("visibilitychange", onVisibility);
    };
  }, [onPressChange]);

  return (
    <button
      type="button"
      disabled={disabled}
      class={`floating-ptt${pressed ? " pressed" : ""}`}
      style={{ right: `${pos.right}px`, bottom: `${pos.bottom}px` }}
      aria-label="Push to Talk (hold to speak, drag to reposition)"
      aria-pressed={pressed}
      onPointerDown={(e) => {
        if (disabled) return;
        e.currentTarget.setPointerCapture(e.pointerId);
        dragRef.current = {
          pointerId: e.pointerId,
          startX: e.clientX,
          startY: e.clientY,
          startRight: pos.right,
          startBottom: pos.bottom,
          moved: false,
        };
        onPressChange(true);
      }}
      onPointerMove={(e) => {
        const drag = dragRef.current;
        if (!drag || drag.pointerId !== e.pointerId) return;
        const dx = e.clientX - drag.startX;
        const dy = e.clientY - drag.startY;
        if (Math.hypot(dx, dy) > 10) {
          drag.moved = true;
          const nextRight = Math.max(8, Math.min(window.innerWidth - 88, drag.startRight - dx));
          const nextBottom = Math.max(8, Math.min(window.innerHeight - 88, drag.startBottom - dy));
          setPos({ right: nextRight, bottom: nextBottom });
        }
      }}
      onPointerUp={(e) => {
        if (dragRef.current?.pointerId === e.pointerId) {
          dragRef.current = null;
          onPressChange(false);
        }
      }}
      onPointerCancel={() => {
        dragRef.current = null;
        onPressChange(false);
      }}
      onKeyDown={(e) => {
        if (e.key === " " || e.key === "Enter") {
          e.preventDefault();
          onPressChange(true);
        }
      }}
      onKeyUp={(e) => {
        if (e.key === " " || e.key === "Enter") {
          e.preventDefault();
          onPressChange(false);
        }
      }}
    >
      {pressed ? <IconMic size={22} /> : <IconMicOff size={22} />}
      <span>{pressed ? "TALK" : "PTT"}</span>
    </button>
  );
}
