(() => {
  "use strict";

  const state = {
    activeTab: "status",
    qrExpiresAt: null,
    qrTimerId: null,
    statusTimerId: null,
    logsTimerId: null,
    confirmRevokeId: null,
  };

  function $(id) {
    return document.getElementById(id);
  }

  function showToast(message, kind = "ok") {
    const container = $("toastContainer");
    const toast = document.createElement("div");
    toast.className = `toast ${kind === "danger" ? "toast-danger" : "toast-ok"}`;
    toast.textContent = message;
    container.appendChild(toast);
    window.setTimeout(() => {
      toast.remove();
    }, 3600);
  }

  async function apiRequest(path, options = {}) {
    const fetchOptions = {
      credentials: "same-origin",
      headers: {
        "Accept": "application/json",
        ...(options.body ? { "Content-Type": "application/json" } : {}),
        ...(options.headers || {}),
      },
      ...options,
    };
    const response = await fetch(path, fetchOptions);
    const contentType = response.headers.get("content-type") || "";
    const data = contentType.includes("application/json")
      ? await response.json()
      : { detail: await response.text() };

    if (!response.ok) {
      const errMsg = data.detail || data.error || `Error HTTP ${response.status}`;
      throw new Error(errMsg);
    }
    return data;
  }

  function setPill(el, text, variant) {
    if (!el) return;
    el.textContent = text;
    el.className = `pill pill-${variant}`;
  }

  function formatTimestamp(ts) {
    if (!ts) return "—";
    try {
      return new Date(ts * 1000).toLocaleString("es-ES", {
        day: "2-digit",
        month: "2-digit",
        hour: "2-digit",
        minute: "2-digit",
        second: "2-digit",
      });
    } catch (_err) {
      return String(ts);
    }
  }

  // ==========================================
  // Navegación por pestañas
  // ==========================================
  function activateTab(tabName) {
    state.activeTab = tabName;
    document.querySelectorAll(".nav-btn").forEach((btn) => {
      btn.classList.toggle("active", btn.dataset.tab === tabName);
    });
    document.querySelectorAll(".tab-panel").forEach((panel) => {
      panel.classList.toggle("active", panel.id === `tab-${tabName}`);
    });

    if (tabName === "devices") {
      loadDevices();
    } else if (tabName === "config") {
      loadConfig();
    } else if (tabName === "logs") {
      loadLogs();
    }
  }

  // ==========================================
  // Estado en tiempo real (/api/status cada 3s)
  // ==========================================
  function renderStatus(data) {
    const srv = data.server || {};
    const ts = data.tailscale || {};
    const dc = data.discord || {};
    const sp = data.spotify || {};
    const perm = data.permissions || {};

    $("hostVersionLabel").textContent = `v${data.host_version || "2.0.0"}`;
    $("valHostVersion").textContent = `v${data.host_version || "2.0.0"}`;
    $("navDevicesCount").textContent = String(data.devices_count || 0);
    $("valDevicesCount").textContent = String(data.devices_count || 0);

    // Sidebar status indicator
    const dot = $("sidebarStatusDot");
    dot.className = "status-dot";
    if (srv.state === "running") {
      dot.classList.add("dot-ok");
      setPill($("pillTlsState"), "TLS Activo", "ok");
    } else if (srv.state === "waiting_tailscale") {
      dot.classList.add("dot-warn");
      setPill($("pillTlsState"), "Esperando Tailscale", "warn");
    } else if (srv.state === "error") {
      dot.classList.add("dot-danger");
      setPill($("pillTlsState"), srv.error_title || "Error TLS", "danger");
    } else {
      dot.classList.add("dot-warn");
      setPill($("pillTlsState"), "Detenido", "muted");
    }

    $("sidebarStatusLabel").textContent = srv.status_label || "Estado desconocido";
    $("sidebarEndpoint").textContent = srv.endpoint || "Sin interfaz activa";

    // Banner de error / espera Tailscale
    const banner = $("tlsErrorBanner");
    if (srv.state === "error" || srv.state === "waiting_tailscale") {
      banner.classList.remove("hidden");
      banner.classList.toggle("banner-warn", srv.state === "waiting_tailscale");
      $("tlsErrorTitle").textContent = srv.error_title || srv.status_label || "Error al iniciar";
      $("tlsErrorDetail").textContent =
        srv.error_detail || "Reintenta el inicio cuando la red o el puerto estén disponibles.";
    } else {
      banner.classList.add("hidden");
    }

    // Tarjeta TLS
    $("valEndpoint").textContent = srv.endpoint ? `wss://${srv.endpoint}` : "Sin enlazar";
    $("valFingerprint").textContent = srv.tls_fingerprint_prefix
      ? `${srv.tls_fingerprint_prefix}...`
      : "—";
    $("valNetworkMode").textContent = srv.dev_mode
      ? "Desarrollo Local (127.0.0.1)"
      : "Tailscale Zero-Trust (100.x.x.x)";

    // Tarjeta Tailscale
    if (ts.connected && ts.ip) {
      setPill($("pillTailscale"), "Conectado", "ok");
      $("valTailscaleIp").textContent = ts.ip;
    } else {
      setPill($("pillTailscale"), "Desconectado", "warn");
      $("valTailscaleIp").textContent = "Sin IP 100.x.x.x";
    }
    $("valServerPort").textContent = String(srv.port || 8443);

    // Tarjeta Discord
    if (dc.running && dc.rpc_configured) {
      setPill($("pillDiscord"), "RPC Listo", "ok");
    } else if (dc.running) {
      setPill($("pillDiscord"), "Modo Básico", "info");
    } else {
      setPill($("pillDiscord"), "Discord Cerrado", "muted");
    }
    $("valDiscordRunning").textContent = dc.running ? "En ejecución" : "Cerrado";
    $("valDiscordCreds").textContent = dc.rpc_configured ? "Configuradas (DPAPI)" : "No configuradas";
    $("valDiscordHotkey").textContent = dc.stream_hotkey || "Ctrl+Shift+F9";

    // Tarjeta Spotify
    if (sp.api_configured && sp.running) {
      setPill($("pillSpotify"), "Conectado", "ok");
    } else if (sp.api_configured) {
      setPill($("pillSpotify"), "API Configurada", "info");
    } else {
      setPill($("pillSpotify"), "Sin configurar", "muted");
    }
    $("valSpotifyRunning").textContent = sp.running ? "En ejecución" : "Cerrado";
    $("valSpotifyCreds").textContent = sp.api_configured ? "Configuradas (DPAPI)" : "No configuradas";
    $("valSpotifyMode").textContent = sp.api_configured ? "Spotify Web API" : "Control multimedia básico";

    // Permisos
    setPill(
      $("pillAdmin"),
      perm.is_admin ? "Administrador" : "Usuario estándar",
      perm.is_admin ? "ok" : "muted"
    );
    $("valAdminState").textContent = perm.is_admin ? "Elevado (UAC)" : "Estándar";
    $("valAutostartState").textContent = perm.autostart_enabled ? "Activado" : "Desactivado";
    $("valPinState").textContent = perm.unlock_pin_configured ? "Configurado" : "No configurado";
  }

  async function refreshStatus() {
    try {
      const data = await apiRequest("/api/status");
      renderStatus(data);
    } catch (_err) {
      setPill($("pillTlsState"), "Panel desconectado", "danger");
    }
  }

  async function retryServerStart() {
    const btns = [$("btnRetryHeader"), $("btnRetryBanner")];
    btns.forEach((b) => {
      if (b) b.disabled = true;
    });
    try {
      const data = await apiRequest("/api/server/retry", { method: "POST" });
      renderStatus(data);
      const srv = data.server || {};
      if (srv.state === "running") {
        showToast("Servidor TLS iniciado correctamente.");
      } else {
        showToast(srv.error_detail || srv.status_label || "Reintento ejecutado.", "danger");
      }
    } catch (err) {
      showToast(err.message, "danger");
    } finally {
      btns.forEach((b) => {
        if (b) b.disabled = false;
      });
    }
  }

  // ==========================================
  // Modal QR (/api/pairing/qr)
  // ==========================================
  function stopQrCountdown() {
    if (state.qrTimerId !== null) {
      window.clearInterval(state.qrTimerId);
      state.qrTimerId = null;
    }
  }

  function updateQrCountdown() {
    if (!state.qrExpiresAt) return;
    const remaining = Math.max(0, state.qrExpiresAt - Math.floor(Date.now() / 1000));
    const mins = Math.floor(remaining / 60);
    const secs = remaining % 60;
    $("qrCountdown").textContent =
      remaining > 0 ? `${String(mins).padStart(2, "0")}:${String(secs).padStart(2, "0")}` : "Expirado";
    if (remaining <= 0) {
      stopQrCountdown();
    }
  }

  async function generateQr() {
    stopQrCountdown();
    $("qrLoading").textContent = "Generando desafío firmado...";
    $("qrLoading").classList.remove("hidden");
    $("qrImage").classList.add("hidden");
    $("qrEndpoint").textContent = "—";
    $("qrFingerprint").textContent = "—";
    $("qrCountdown").textContent = "—";

    try {
      const data = await apiRequest("/api/pairing/qr", {
        method: "POST",
        body: JSON.stringify({ ttl_seconds: 300 }),
      });
      $("qrImage").src = `data:image/png;base64,${data.qr_png_base64}`;
      $("qrImage").classList.remove("hidden");
      $("qrLoading").classList.add("hidden");
      $("qrEndpoint").textContent = data.endpoint || "—";
      $("qrFingerprint").textContent = data.tls_fingerprint_prefix
        ? `${data.tls_fingerprint_prefix}...`
        : "—";
      state.qrExpiresAt = data.expires_at;
      updateQrCountdown();
      state.qrTimerId = window.setInterval(updateQrCountdown, 1000);
    } catch (err) {
      $("qrLoading").textContent = err.message;
      showToast(err.message, "danger");
    }
  }

  function openQrModal() {
    $("qrModal").classList.remove("hidden");
    generateQr();
  }

  function closeQrModal() {
    stopQrCountdown();
    $("qrModal").classList.add("hidden");
  }

  // ==========================================
  // Dispositivos (/api/devices)
  // ==========================================
  async function loadDevices() {
    try {
      const data = await apiRequest("/api/devices");
      const list = $("devicesList");
      const empty = $("devicesEmpty");
      list.textContent = "";

      const devices = data.devices || [];
      $("navDevicesCount").textContent = String(devices.length);

      if (devices.length === 0) {
        empty.classList.remove("hidden");
        return;
      }
      empty.classList.add("hidden");

      devices.forEach((dev) => {
        const row = document.createElement("div");
        row.className = "device-row";

        const meta = document.createElement("div");
        meta.className = "device-meta";

        const title = document.createElement("div");
        title.className = "device-title";
        const nameSpan = document.createElement("span");
        nameSpan.textContent = dev.label || "Dispositivo móvil";
        const badge = document.createElement("span");
        badge.className = "pill pill-ok";
        badge.textContent = "Autorizado";
        title.appendChild(nameSpan);
        title.appendChild(badge);

        const sub = document.createElement("div");
        sub.className = "device-sub mono";
        const shortId = dev.device_id ? `${dev.device_id.slice(0, 16)}...` : "—";
        sub.textContent = `ID: ${shortId} · Vinculado: ${formatTimestamp(dev.registered_at)}`;
        sub.title = dev.device_id || "";

        meta.appendChild(title);
        meta.appendChild(sub);

        const actions = document.createElement("div");
        actions.className = "header-actions";

        const isConfirming = state.confirmRevokeId === dev.device_id;
        const revokeBtn = document.createElement("button");
        revokeBtn.type = "button";
        revokeBtn.className = isConfirming ? "btn btn-danger" : "btn btn-danger-ghost";
        revokeBtn.textContent = isConfirming ? "Confirmar revocación" : "Revocar";
        revokeBtn.addEventListener("click", async () => {
          if (state.confirmRevokeId !== dev.device_id) {
            state.confirmRevokeId = dev.device_id;
            loadDevices();
            return;
          }
          state.confirmRevokeId = null;
          revokeBtn.disabled = true;
          try {
            await apiRequest(`/api/devices/${encodeURIComponent(dev.device_id)}`, {
              method: "DELETE",
            });
            showToast(`Dispositivo "${dev.label}" revocado.`);
            await loadDevices();
            await refreshStatus();
          } catch (err) {
            showToast(err.message, "danger");
            revokeBtn.disabled = false;
          }
        });

        actions.appendChild(revokeBtn);
        row.appendChild(meta);
        row.appendChild(actions);
        list.appendChild(row);
      });
    } catch (err) {
      showToast(err.message, "danger");
    }
  }

  // ==========================================
  // Configuración (/api/config)
  // ==========================================
  async function loadConfig() {
    try {
      const cfg = await apiRequest("/api/config");
      const net = cfg.network || {};
      const dc = cfg.discord || {};
      const sp = cfg.spotify || {};
      const sec = cfg.security || {};

      $("cfgNetworkMode").value = net.dev_mode ? "dev" : "tailscale";
      $("cfgPort").value = String(net.port || 8443);
      $("cfgAutoStart").checked = Boolean(net.auto_start);

      setPill(
        $("cfgDiscordBadge"),
        dc.configured ? "Configurado" : "Sin configurar",
        dc.configured ? "ok" : "muted"
      );
      $("cfgDiscordClientId").value = "";
      $("cfgDiscordClientSecret").value = "";
      $("cfgDiscordRedirectUri").value = dc.redirect_uri || "";
      $("cfgDiscordHotkey").value = dc.stream_hotkey || "Ctrl+Shift+F9";
      $("cfgDiscordQuality").value = dc.preferred_quality || "1080p";
      $("cfgDiscordFps").value = String(dc.preferred_fps || 60);
      $("cfgDiscordStreamAudio").checked = Boolean(dc.stream_audio);

      setPill(
        $("cfgSpotifyBadge"),
        sp.configured ? "Configurado" : "Sin configurar",
        sp.configured ? "ok" : "muted"
      );
      $("cfgSpotifyClientId").value = "";
      $("cfgSpotifyClientSecret").value = "";
      $("cfgSpotifyRedirectUri").value = sp.redirect_uri || "";

      setPill(
        $("cfgPinBadge"),
        sec.unlock_pin_configured ? "PIN activo (DPAPI)" : "Sin PIN",
        sec.unlock_pin_configured ? "ok" : "muted"
      );
      $("cfgUnlockPin").value = "";
    } catch (err) {
      showToast(err.message, "danger");
    }
  }

  async function saveConfigPatch(patch, successMsg) {
    try {
      await apiRequest("/api/config", {
        method: "POST",
        body: JSON.stringify(patch),
      });
      showToast(successMsg);
      await loadConfig();
      await refreshStatus();
    } catch (err) {
      showToast(err.message, "danger");
    }
  }

  // ==========================================
  // Logs (/api/logs)
  // ==========================================
  async function loadLogs() {
    try {
      const data = await apiRequest("/api/logs?limit=100");
      const consoleEl = $("logsConsole");
      consoleEl.textContent = "";
      const lines = data.lines || [];
      $("logsMeta").textContent = `${lines.length} eventos mostrados · ${data.log_file || "audit.log"}`;

      if (lines.length === 0) {
        const empty = document.createElement("div");
        empty.className = "muted";
        empty.textContent = "Aún no hay entradas registradas en el log de auditoría.";
        consoleEl.appendChild(empty);
        return;
      }

      lines
        .slice()
        .reverse()
        .forEach((entry) => {
          const row = document.createElement("div");
          row.className = "log-entry";

          const tsEl = document.createElement("span");
          tsEl.className = "log-ts";
          tsEl.textContent = formatTimestamp(entry.timestamp_utc);

          const typeEl = document.createElement("span");
          typeEl.className = "log-type";
          typeEl.textContent = entry.event_type || "LOG";

          const detailEl = document.createElement("span");
          detailEl.className = "log-detail";
          const parts = [];
          if (entry.result_status) parts.push(`[${entry.result_status}]`);
          if (entry.command_id) parts.push(`cmd=${entry.command_id}`);
          if (entry.client_ip) parts.push(`ip=${entry.client_ip}`);
          if (entry.device_id_prefix) parts.push(`dev=${entry.device_id_prefix}...`);
          detailEl.textContent = parts.length > 0 ? parts.join(" · ") : entry.raw || "";

          row.appendChild(tsEl);
          row.appendChild(typeEl);
          row.appendChild(detailEl);
          consoleEl.appendChild(row);
        });
    } catch (err) {
      showToast(err.message, "danger");
    }
  }

  function syncLogsAutoRefresh() {
    if (state.logsTimerId !== null) {
      window.clearInterval(state.logsTimerId);
      state.logsTimerId = null;
    }
    if ($("chkAutoRefreshLogs").checked) {
      state.logsTimerId = window.setInterval(() => {
        if (state.activeTab === "logs") {
          loadLogs();
        }
      }, 5000);
    }
  }

  // ==========================================
  // Inicialización de eventos
  // ==========================================
  function bindEvents() {
    document.querySelectorAll(".nav-btn").forEach((btn) => {
      btn.addEventListener("click", () => activateTab(btn.dataset.tab));
    });

    $("btnRetryHeader").addEventListener("click", retryServerStart);
    $("btnRetryBanner").addEventListener("click", retryServerStart);

    $("btnOpenQr").addEventListener("click", openQrModal);
    $("btnOpenQrDevices").addEventListener("click", openQrModal);
    $("btnEmptyQr").addEventListener("click", openQrModal);
    $("btnCloseQr").addEventListener("click", closeQrModal);
    $("btnDoneQr").addEventListener("click", closeQrModal);
    $("btnRegenerateQr").addEventListener("click", generateQr);
    $("qrModal").addEventListener("click", (evt) => {
      if (evt.target === $("qrModal")) {
        closeQrModal();
      }
    });
    document.addEventListener("keydown", (evt) => {
      if (evt.key === "Escape" && !$("qrModal").classList.contains("hidden")) {
        closeQrModal();
      }
    });

    $("btnRefreshDevices").addEventListener("click", loadDevices);
    $("btnReloadConfig").addEventListener("click", loadConfig);
    $("btnRefreshLogs").addEventListener("click", loadLogs);
    $("chkAutoRefreshLogs").addEventListener("change", syncLogsAutoRefresh);

    // Form Red
    $("formNetwork").addEventListener("submit", async (evt) => {
      evt.preventDefault();
      const port = Number.parseInt($("cfgPort").value, 10);
      await saveConfigPatch(
        {
          network: {
            dev_mode: $("cfgNetworkMode").value === "dev",
            port: Number.isFinite(port) ? port : 8443,
            auto_start: $("cfgAutoStart").checked,
          },
        },
        "Configuración de red guardada."
      );
    });

    // Form Discord
    $("formDiscord").addEventListener("submit", async (evt) => {
      evt.preventDefault();
      const discordPatch = {
        stream_hotkey: $("cfgDiscordHotkey").value.trim(),
        preferred_quality: $("cfgDiscordQuality").value,
        preferred_fps: Number.parseInt($("cfgDiscordFps").value, 10),
        stream_audio: $("cfgDiscordStreamAudio").checked,
      };
      const clientId = $("cfgDiscordClientId").value.trim();
      const clientSecret = $("cfgDiscordClientSecret").value.trim();
      const redirectUri = $("cfgDiscordRedirectUri").value.trim();
      if (clientId) {
        discordPatch.client_id = clientId;
        if (clientSecret) discordPatch.client_secret = clientSecret;
        if (redirectUri) discordPatch.redirect_uri = redirectUri;
      }
      await saveConfigPatch({ discord: discordPatch }, "Configuración de Discord guardada.");
    });

    $("btnClearDiscord").addEventListener("click", async () => {
      await saveConfigPatch(
        { discord: { clear_credentials: true } },
        "Credenciales de Discord eliminadas."
      );
    });

    // Form Spotify
    $("formSpotify").addEventListener("submit", async (evt) => {
      evt.preventDefault();
      const clientId = $("cfgSpotifyClientId").value.trim();
      if (!clientId) {
        showToast("Introduce un Client ID de Spotify para guardar credenciales.", "danger");
        return;
      }
      const spotifyPatch = { client_id: clientId };
      const clientSecret = $("cfgSpotifyClientSecret").value.trim();
      const redirectUri = $("cfgSpotifyRedirectUri").value.trim();
      if (clientSecret) spotifyPatch.client_secret = clientSecret;
      if (redirectUri) spotifyPatch.redirect_uri = redirectUri;
      await saveConfigPatch({ spotify: spotifyPatch }, "Credenciales de Spotify guardadas.");
    });

    $("btnClearSpotify").addEventListener("click", async () => {
      await saveConfigPatch(
        { spotify: { clear_credentials: true } },
        "Credenciales de Spotify eliminadas."
      );
    });

    // Form Seguridad / PIN
    $("formSecurity").addEventListener("submit", async (evt) => {
      evt.preventDefault();
      const pin = $("cfgUnlockPin").value.trim();
      if (pin.length < 4) {
        showToast("El PIN debe tener al menos 4 caracteres.", "danger");
        return;
      }
      await saveConfigPatch(
        { security: { unlock_pin: pin } },
        "PIN de desbloqueo guardado cifrado con DPAPI."
      );
    });

    $("btnClearPin").addEventListener("click", async () => {
      await saveConfigPatch(
        { security: { clear_unlock_pin: true } },
        "PIN de desbloqueo eliminado."
      );
    });
  }

  document.addEventListener("DOMContentLoaded", () => {
    bindEvents();
    refreshStatus();
    loadConfig();
    syncLogsAutoRefresh();
    state.statusTimerId = window.setInterval(refreshStatus, 3000);
  });
})();
