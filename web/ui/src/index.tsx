import { render } from "@solidjs/web";
import { Start } from "./Start";
import "./soluid.css";
import "./app.css";

const root = document.getElementById("app");
if (!root) throw new Error("#app is missing");
render(() => <Start />, root);
