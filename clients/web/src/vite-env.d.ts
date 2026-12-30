/// <reference types="vite/client" />

interface ImportMetaEnv {
  readonly VITE_MUMBO_VERSION?: string;
}

declare const __MUMBO_APP_VERSION__: string | undefined;
declare const __MUMBO_WEB_VERSION__: string | undefined;
