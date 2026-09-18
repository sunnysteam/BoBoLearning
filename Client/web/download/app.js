(() => {
  "use strict";

  const endpoint = new URL("../api/v1/app-updates/latest", window.location.href);
  const versionName = document.querySelector("#version-name");
  const fileSize = document.querySelector("#file-size");
  const packageMeta = document.querySelector("#package-meta");
  const releaseNotes = document.querySelector("#release-notes");
  const downloadButton = document.querySelector("#download-button");
  const downloadButtonLabel = document.querySelector("#download-button-label");
  const errorPanel = document.querySelector("#load-error");
  const errorMessage = document.querySelector("#error-message");
  const retryButton = document.querySelector("#retry-button");

  const formatBytes = (bytes) => {
    const value = Number(bytes);
    if (!Number.isFinite(value) || value <= 0) {
      throw new Error("安装包大小无效");
    }
    const megabytes = value / 1024 / 1024;
    const formatter = new Intl.NumberFormat("zh-CN", {
      minimumFractionDigits: 1,
      maximumFractionDigits: 1,
    });
    return formatter.format(megabytes) + " MB";
  };

  const formatPublishedDate = (value) => {
    const date = new Date(value);
    if (Number.isNaN(date.getTime())) {
      return "最新发布";
    }
    return new Intl.DateTimeFormat("zh-CN", {
      year: "numeric",
      month: "long",
      day: "numeric",
    }).format(date);
  };

  const validateManifest = (payload) => {
    const data = payload && typeof payload === "object" && payload.data
      ? payload.data
      : payload;
    if (!data || typeof data !== "object") {
      throw new Error("服务器返回的数据格式不正确");
    }
    if (
      typeof data.versionName !== "string" ||
      !Number.isInteger(Number(data.versionCode)) ||
      typeof data.downloadUrl !== "string" ||
      !Array.isArray(data.releaseNotes)
    ) {
      throw new Error("最新版本信息不完整");
    }

    const downloadUrl = new URL(data.downloadUrl, window.location.origin);
    if (
      downloadUrl.origin !== window.location.origin ||
      !downloadUrl.pathname.startsWith("/api/v1/app-updates/packages/") ||
      !downloadUrl.pathname.endsWith(".apk")
    ) {
      throw new Error("安装包下载地址未通过安全检查");
    }

    return { ...data, downloadUrl };
  };

  const setLoading = () => {
    versionName.textContent = "正在获取...";
    versionName.classList.add("loading-text");
    fileSize.textContent = "正在获取...";
    fileSize.classList.add("loading-text");
    packageMeta.textContent = "正在读取最新安装包信息";
    releaseNotes.replaceChildren(
      Object.assign(document.createElement("li"), {
        textContent: "正在读取更新内容...",
      }),
    );
    downloadButton.removeAttribute("href");
    downloadButton.removeAttribute("download");
    downloadButton.setAttribute("aria-disabled", "true");
    downloadButton.setAttribute("tabindex", "-1");
    downloadButton.classList.add("is-disabled");
    downloadButtonLabel.textContent = "正在准备下载";
    errorPanel.hidden = true;
    retryButton.disabled = true;
  };

  const renderManifest = (manifest) => {
    versionName.textContent = "v" + manifest.versionName;
    versionName.classList.remove("loading-text");
    fileSize.textContent = formatBytes(manifest.sizeBytes);
    fileSize.classList.remove("loading-text");
    packageMeta.textContent =
      "构建 " + manifest.versionCode + " · " + formatPublishedDate(manifest.publishedAt);

    const notes = manifest.releaseNotes
      .filter((note) => typeof note === "string" && note.trim())
      .slice(0, 8);
    const visibleNotes = notes.length > 0 ? notes : ["优化使用体验与播放稳定性"];
    releaseNotes.replaceChildren(
      ...visibleNotes.map((note) =>
        Object.assign(document.createElement("li"), {
          textContent: note.trim(),
        }),
      ),
    );

    downloadButton.href = manifest.downloadUrl.href;
    downloadButton.download =
      "bobo-learning-" + manifest.versionName + "-" + manifest.versionCode + ".apk";
    downloadButton.removeAttribute("aria-disabled");
    downloadButton.removeAttribute("tabindex");
    downloadButton.classList.remove("is-disabled");
    downloadButtonLabel.textContent = "下载 Android 版";
    errorPanel.hidden = true;
  };

  const renderError = (error) => {
    versionName.textContent = "获取失败";
    fileSize.textContent = "—";
    packageMeta.textContent = "没有开始下载，请先重新获取版本信息";
    releaseNotes.replaceChildren(
      Object.assign(document.createElement("li"), {
        textContent: "版本信息暂时不可用，请稍后重试。",
      }),
    );
    downloadButtonLabel.textContent = "暂时无法下载";
    errorMessage.textContent =
      error instanceof Error && error.message
        ? error.message + "，请检查网络后重试。"
        : "请检查网络后重试。";
    errorPanel.hidden = false;
    retryButton.disabled = false;
  };

  const loadManifest = async () => {
    setLoading();
    const controller = new AbortController();
    const timeout = window.setTimeout(() => controller.abort(), 10000);
    try {
      const response = await fetch(endpoint, {
        cache: "no-store",
        credentials: "omit",
        headers: { Accept: "application/json" },
        signal: controller.signal,
      });
      if (!response.ok) {
        throw new Error("服务器返回 " + response.status);
      }
      renderManifest(validateManifest(await response.json()));
    } catch (error) {
      renderError(
        error instanceof DOMException && error.name === "AbortError"
          ? new Error("请求超时")
          : error,
      );
    } finally {
      window.clearTimeout(timeout);
    }
  };

  downloadButton.addEventListener("click", (event) => {
    if (downloadButton.getAttribute("aria-disabled") === "true") {
      event.preventDefault();
    }
  });
  retryButton.addEventListener("click", loadManifest);

  loadManifest();
})();
