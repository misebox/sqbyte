import { render } from "@solidjs/web";
import { App } from "./App";
import "./soluid.css";
import "./app.css";

const root = document.getElementById("app");
if (!root) throw new Error("#app is missing");
render(() => <App />, root);
