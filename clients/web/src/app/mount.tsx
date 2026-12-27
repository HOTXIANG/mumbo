import { render } from "preact";
import "../styles/theme.css";
import { LiveKitWebVoiceTransport } from "../livekit-transport.ts";
import { MumboWebClientController } from "./client-controller.ts";
import { createBrowserLiveKitRoomFactory } from "./livekit-browser.ts";
import { App } from "./App.tsx";

export function mountMumboWebApp(container: HTMLElement): () => void {
  let controllerRef: MumboWebClientController | null = null;
  const roomFactory = createBrowserLiveKitRoomFactory();
  const transport = new LiveKitWebVoiceTransport({
    roomFactory,
    qosPollIntervalMs: 3000,
    onQoSUpdate: (snapshot) => {
      controllerRef?.handleQoSUpdate(snapshot);
    },
  });
  const controller = new MumboWebClientController({
    transport,
    roomFactory,
    attachMcpBridge: true,
  });
  controllerRef = controller;

  const refreshQoS = () => {
    void transport.collectMediaQoS().catch(() => {
      // Ignore stats polling errors when disconnected or unsupported.
    });
  };

  render(<App controller={controller} onRefreshQoS={refreshQoS} />, container);
  controller.scheduleDeferredUpdateCheck();

  return () => {
    render(null, container);
    controller.dispose();
    void transport.disconnect();
  };
}
