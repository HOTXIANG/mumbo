import { render } from "preact";
import "./styles/theme.css";
import { App } from "./app/App.tsx";

const root = document.getElementById("app");
if (root) {
  render(<App />, root);
}
