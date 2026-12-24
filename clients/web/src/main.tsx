import { mountMumboWebApp } from "./app/mount.tsx";

const root = document.getElementById("app");
if (root) {
  mountMumboWebApp(root);
}
