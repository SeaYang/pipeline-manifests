// 运行时前端配置默认模板（模式二）：容器启动时由 entrypoint 用环境变量渲染为 html/config.js。
// 应用可在 dist 根放置自己的 config.template.js 覆盖本默认模板；自定义模板若用到新变量，
// 需在容器环境变量 CONFIG_JS_VARS（空格分隔，默认 "API_BASE APP_ENV"）中声明。
// 前端在 index.html 的 <head> 里以 <script src="/config.js"> 先于业务 bundle 加载，
// 代码读 window.__APP_CONFIG__ 而不是 import.meta.env。
// 严禁放密钥——此文件对浏览器公开。
window.__APP_CONFIG__ = {
  API_BASE: "${API_BASE}",
  APP_ENV: "${APP_ENV}"
};
