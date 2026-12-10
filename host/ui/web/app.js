(() => {
  "use strict";

  const state = {
    activeTab: "status",
    qrGeneration: 0,
    qrOpener: null,
    qrExpiresAt: null,
    qrTimerId: null,
    statusTimerId: null,
    logsTimerId: null,
    confirmRevokeId: null,
    devices: [],
    statusInFlight: false,
    logsInFlight: false,
    discordAuthInFlight: false,
    spotifyAuthInFlight: false,
    discordReadyForAuth: false,
    spotifyReadyForAuth: false,
    updateCheckInFlight: false,
    updateApplyInFlight: false,
    updateAvailable: false,
    confirmHostUpdate: false,
    updateCurrentLabelPinned: false,
    lastLogsSignature: null,
  };

  function $(id) {
    return document.getElementById(id);
  }

  function setText(el, value) {
    if (!el) return;
    const strVal = String(value);
    if (el.textContent !== strVal) {
      el.textContent = strVal;
    }
  }

  function setClass(el, className) {
    if (!el) return;
    if (el.className !== className) {
      el.className = className;
    }
  }

  function showToast(message, kind = "ok") {
    const container = $("toastContainer");
    const toast = document.createElement("div");
    toast.className = `toast ${kind === "danger" ? "toast-danger" : "toast-ok"}`;
    toast.textContent = message;
    container.appendChild(toast);
    window.setTimeout(() => {
      toast.classList.add("toast-leaving");
      window.setTimeout(() => {
        toast.remove();
      }, 220);
    }, 3400);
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
    setText(el, text);
    setClass(el, `pill pill-${variant}`);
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
      const current = btn.dataset.tab === tabName;
      btn.classList.toggle("active", current);
      if (current) btn.setAttribute("aria-current", "page");
      else btn.removeAttribute("aria-current");
    });
    document.querySelectorAll(".tab-panel").forEach((panel) => {
      panel.classList.toggle("active", panel.id === `tab-${tabName}`);
    });

    if (tabName === "devices") {
      loadDevices();
    } else if (tabName === "config") {
      loadConfig();
    }
    syncLogsAutoRefresh();
  }

  // ==========================================
  // Estado en tiempo real (/api/status cada 3s)
  // ==========================================
  function renderStatus(data) {
    const srv = data.server || {};
    const running = srv.state === "running";
    const paired = data.devices_count > 0;
    setText($("homeState"), running ? "Host disponible" : srv.status_label || "Host detenido");
    setText($("homeDetail"), running
      ? (paired ? `${data.devices_count} dispositivos vinculados a este PC.` : "Vincula tu primer teléfono para controlar este PC.")
      : "Consulta el diagnóstico para recuperar la conexión.");
    const qrButton = $("btnOpenQr");
    const placement = running && !paired ? $("homeActions") : $("diagnosticActions");
    if (qrButton.parentElement !== placement) placement.appendChild(qrButton);
    qrButton.classList.remove("hidden");
    qrButton.classList.toggle("btn-primary", running && !paired);
    qrButton.classList.toggle("btn-secondary", !running || paired);
    $("btnManageDevices").classList.toggle("hidden", !running || !paired);
    $("btnHomeDiagnostic").classList.toggle("hidden", running);
    $("diagnosticData").hidden = false;
    const ts = data.tailscale || {};
    const dc = data.discord || {};
    const sp = data.spotify || {};
    const perm = data.permissions || {};

    setText($("hostVersionLabel"), `v${data.host_version || "2.0.0"}`);
    setText($("valHostVersion"), `v${data.host_version || "2.0.0"}`);
    if (!state.updateCurrentLabelPinned) {
      setText($("valUpdateCurrentVersion"), `v${data.host_version || "2.0.0"}`);
    }
    setText($("navDevicesCount"), String(data.devices_count || 0));
    setText($("valDevicesCount"), String(data.devices_count || 0));

    // Sidebar status indicator (sin parpadeos al mutar solo si cambia)
    const dot = $("sidebarStatusDot");
    if (srv.state === "running") {
      setClass(dot, "status-dot dot-ok");
      setPill($("pillTlsState"), "TLS Activo", "ok");
    } else if (srv.state === "waiting_tailscale") {
      setClass(dot, "status-dot dot-warn");
      setPill($("pillTlsState"), "Esperando Tailscale", "warn");
    } else if (srv.state === "error") {
      setClass(dot, "status-dot dot-danger");
      setPill($("pillTlsState"), srv.error_title || "Error TLS", "danger");
    } else {
      setClass(dot, "status-dot dot-warn");
      setPill($("pillTlsState"), "Detenido", "muted");
    }

    setText($("sidebarStatusLabel"), srv.status_label || "Estado desconocido");
    setText($("sidebarEndpoint"), srv.endpoint || "Sin interfaz activa");

    // Banner de error / espera Tailscale
    const banner = $("tlsErrorBanner");
    if (srv.state === "error" || srv.state === "waiting_tailscale") {
      banner.classList.remove("hidden");
      banner.classList.toggle("banner-warn", srv.state === "waiting_tailscale");
      setText($("tlsErrorTitle"), srv.error_title || srv.status_label || "Error al iniciar");
      setText(
        $("tlsErrorDetail"),
        srv.error_detail || "Reintenta el inicio cuando la red o el puerto estén disponibles."
      );
    } else {
      banner.classList.add("hidden");
    }

    // Tarjeta TLS
    setText($("valEndpoint"), srv.endpoint ? `wss://${srv.endpoint}` : "Sin enlazar");
    setText(
      $("valFingerprint"),
      srv.tls_fingerprint_prefix ? `${srv.tls_fingerprint_prefix}...` : "—"
    );
    setText(
      $("valNetworkMode"),
      srv.dev_mode ? "Desarrollo Local (127.0.0.1)" : "Tailscale Zero-Trust (100.x.x.x)"
    );

    // Tarjeta Tailscale
    if (ts.connected && ts.ip) {
      setPill($("pillTailscale"), "Conectado", "ok");
      setText($("valTailscaleIp"), ts.ip);
    } else {
      setPill($("pillTailscale"), "Desconectado", "warn");
      setText($("valTailscaleIp"), "Sin IP 100.x.x.x");
    }
    const portText = srv.fallback_active
      ? `${srv.port} (respaldo de ${srv.configured_port || 8443})`
      : String(srv.port || 8443);
    setText($("valServerPort"), portText);

    // Tarjeta Discord
    if (dc.running && dc.oauth_authorized) {
      setPill($("pillDiscord"), "RPC Autorizado", "ok");
    } else if (dc.running && dc.rpc_configured) {
      setPill($("pillDiscord"), "Pendiente autorizar", "warn");
    } else if (dc.running) {
      setPill($("pillDiscord"), "Modo Básico", "info");
    } else {
      setPill($("pillDiscord"), "Discord Cerrado", "muted");
    }
    setText($("valDiscordRunning"), dc.running ? "En ejecución" : "Cerrado");
    setText(
      $("valDiscordCreds"),
      dc.oauth_authorized
        ? "Autorizadas OAuth2 (DPAPI)"
        : dc.rpc_configured
          ? "Guardadas (pendiente autorizar)"
          : "No configuradas"
    );
    setText($("valDiscordHotkey"), dc.stream_hotkey || "Ctrl+Shift+F9");

    // Tarjeta Spotify
    if (sp.oauth_authorized && sp.running) {
      setPill($("pillSpotify"), "Conectado (OAuth2)", "ok");
    } else if (sp.oauth_authorized) {
      setPill($("pillSpotify"), "Autorizado (OAuth2)", "ok");
    } else if (sp.api_configured) {
      setPill($("pillSpotify"), "Pendiente autorizar", "warn");
    } else {
      setPill($("pillSpotify"), "Sin configurar", "muted");
    }
    setText($("valSpotifyRunning"), sp.running ? "En ejecución" : "Cerrado");
    setText(
      $("valSpotifyCreds"),
      sp.oauth_authorized
        ? "Autorizadas OAuth2 (DPAPI)"
        : sp.api_configured
          ? "Guardadas (pendiente autorizar)"
          : "No configuradas"
    );
    setText(
      $("valSpotifyMode"),
      sp.oauth_authorized
        ? "Spotify Web API (OAuth2 activo)"
        : sp.api_configured
          ? "Spotify Web API (requiere autorizar)"
          : "Control multimedia básico"
    );

    // Permisos
    setPill(
      $("pillAdmin"),
      perm.is_admin ? "Administrador" : "Usuario estándar",
      perm.is_admin ? "ok" : "muted"
    );
    setText($("valAdminState"), perm.is_admin ? "Elevado (UAC)" : "Estándar");
    setText($("valAutostartState"), perm.autostart_enabled ? "Activado" : "Desactivado");
  }

  async function refreshStatus() {
    if (state.statusInFlight) return;
    state.statusInFlight = true;
    try {
      const data = await apiRequest("/api/status");
      renderStatus(data);
    } catch (_err) {
      setText($("homeState"), "Se perdió la conexión con el Host");
      setText($("homeDetail"), "Los datos del servidor están temporalmente fuera de alcance.");
      setText($("navDevicesCount"), "—");
      $("diagnosticData").hidden = true;
      $("tlsErrorBanner").classList.add("hidden");
      const qrButton = $("btnOpenQr");
      if (qrButton.parentElement !== $("diagnosticActions")) $("diagnosticActions").appendChild(qrButton);
      setClass(qrButton, "btn btn-secondary");
      $("btnManageDevices").classList.add("hidden");
      $("btnHomeDiagnostic").classList.remove("hidden");
      setPill($("pillTlsState"), "Panel desconectado", "danger");
    } finally {
      state.statusInFlight = false;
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
  // Actualización del Host (/api/update/*)
  // ==========================================
  function syncHostUpdateButtons() {
    const btnCheck = $("btnCheckHostUpdate");
    const btnApply = $("btnApplyHostUpdate");
    const btnCancel = $("btnCancelHostUpdate");
    if (!btnCheck || !btnApply || !btnCancel) return;

    btnCheck.disabled = state.updateCheckInFlight || state.updateApplyInFlight;
    btnCheck.classList.toggle("btn-loading", state.updateCheckInFlight);
    setText(btnCheck, state.updateCheckInFlight ? "Comprobando..." : "Comprobar actualización");

    if (!state.updateAvailable && !state.updateApplyInFlight) {
      btnApply.classList.add("hidden");
      btnCancel.classList.add("hidden");
      btnApply.classList.remove("btn-loading");
      btnApply.disabled = false;
      return;
    }

    btnApply.classList.remove("hidden");
    if (state.updateApplyInFlight) {
      btnApply.disabled = true;
      btnCancel.classList.add("hidden");
      setClass(btnApply, "btn btn-primary btn-loading");
      setText(btnApply, "Actualizando Host...");
    } else if (state.confirmHostUpdate) {
      btnApply.disabled = false;
      btnCancel.classList.remove("hidden");
      setClass(btnApply, "btn btn-warn");
      setText(btnApply, "Confirmar actualización");
    } else {
      btnApply.disabled = false;
      btnCancel.classList.add("hidden");
      setClass(btnApply, "btn btn-primary");
      setText(btnApply, "Actualizar Host ahora");
    }
  }

  async function checkHostUpdate() {
    if (state.updateCheckInFlight || state.updateApplyInFlight) return;
    state.updateCheckInFlight = true;
    state.confirmHostUpdate = false;
    syncHostUpdateButtons();

    try {
      const data = await apiRequest("/api/update/check");
      if (data.current_version) {
        state.updateCurrentLabelPinned = true;
        setText($("valUpdateCurrentVersion"), data.current_version);
      }
      setText($("valUpdateLatestVersion"), data.latest_version || "—");
      setText($("valUpdateMode"), data.update_mode || "—");
      setText($("valUpdateMessage"), data.message || "Comprobación completada.");

      const notesEl = $("valUpdateNotes");
      if (data.release_notes) {
        setText(notesEl, data.release_notes);
        notesEl.classList.remove("hidden");
      } else {
        setText(notesEl, "");
        notesEl.classList.add("hidden");
      }

      if (!data.ok) {
        state.updateAvailable = false;
        setPill($("pillHostUpdate"), "Error al comprobar", "danger");
        showToast(data.message || "No se pudo comprobar actualizaciones.", "danger");
      } else if (data.update_available) {
        state.updateAvailable = true;
        setPill($("pillHostUpdate"), "Actualización disponible", "warn");
        showToast(data.message || "Hay una nueva actualización del Host disponible.");
      } else {
        state.updateAvailable = false;
        setPill($("pillHostUpdate"), "Actualizado", "ok");
        showToast(data.message || "El Host ya está en la última versión.");
      }
    } catch (err) {
      state.updateAvailable = false;
      setPill($("pillHostUpdate"), "Error al comprobar", "danger");
      setText($("valUpdateMessage"), err.message);
      showToast(err.message, "danger");
    } finally {
      state.updateCheckInFlight = false;
      syncHostUpdateButtons();
    }
  }

  async function applyHostUpdate() {
    if (state.updateApplyInFlight || state.updateCheckInFlight || !state.updateAvailable) return;

    if (!state.confirmHostUpdate) {
      state.confirmHostUpdate = true;
      syncHostUpdateButtons();
      return;
    }

    state.confirmHostUpdate = false;
    state.updateApplyInFlight = true;
    setPill($("pillHostUpdate"), "Actualizando...", "info");
    setText($("valUpdateMessage"), "Descargando y aplicando actualización verificada desde GitHub...");
    syncHostUpdateButtons();

    try {
      const data = await apiRequest("/api/update/apply", { method: "POST" });
      setText($("valUpdateMessage"), data.message || "Proceso de actualización finalizado.");
      if (data.ok && data.updated) {
        state.updateAvailable = false;
        if (data.will_restart) {
          setPill($("pillHostUpdate"), "Reiniciando Host...", "info");
        } else {
          setPill(
            $("pillHostUpdate"),
            data.restart_required ? "Reinicio requerido" : "Actualizado",
            data.restart_required ? "warn" : "ok"
          );
        }
        showToast(data.message || "Host actualizado correctamente.");
      } else if (data.ok) {
        state.updateAvailable = false;
        setPill($("pillHostUpdate"), "Actualizado", "ok");
        showToast(data.message || "El Host ya está actualizado.");
      } else {
        setPill($("pillHostUpdate"), "Error al actualizar", "danger");
        showToast(data.message || "No se pudo actualizar el Host.", "danger");
      }
    } catch (err) {
      setPill($("pillHostUpdate"), "Error al actualizar", "danger");
      setText($("valUpdateMessage"), err.message);
      showToast(err.message, "danger");
    } finally {
      state.updateApplyInFlight = false;
      syncHostUpdateButtons();
      await refreshStatus();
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
    const generation = ++state.qrGeneration;
    $("btnRegenerateQr").disabled = true;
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
      if (generation !== state.qrGeneration) return;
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
      if (generation !== state.qrGeneration) return;
      $("qrLoading").textContent = err.message;
      showToast(err.message, "danger");
    } finally {
      if (generation === state.qrGeneration) $("btnRegenerateQr").disabled = false;
    }
  }

  function openQrModal(event) {
    state.qrOpener = event.currentTarget;
    document.querySelector(".app-shell").inert = true;
    $("qrModal").classList.remove("hidden");
    $("btnCloseQr").focus();
    generateQr();
  }

  function closeQrModal() {
    stopQrCountdown();
    ++state.qrGeneration;
    $("qrModal").classList.add("hidden");
    $("qrImage").removeAttribute("src");
    document.querySelector(".app-shell").inert = false;
    const opener = state.qrOpener;
    (opener?.getClientRects().length ? opener : document.querySelector(".nav-btn.active")).focus();
  }

  // ==========================================
  // Dispositivos (/api/devices)
  // ==========================================
  function renderDevicesList() {
    const list = $("devicesList");
    const empty = $("devicesEmpty");
    const devices = state.devices || [];

    list.textContent = "";
    setText($("navDevicesCount"), String(devices.length));

    if (devices.length === 0) {
      empty.classList.remove("hidden");
      return;
    }
    empty.classList.add("hidden");

    const fragment = document.createDocumentFragment();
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


      meta.appendChild(title);
      meta.appendChild(sub);

      const actions = document.createElement("div");
      actions.className = "header-actions";

      const isConfirming = state.confirmRevokeId === dev.device_id;
      if (isConfirming) {
        const cancelBtn = document.createElement("button");
        cancelBtn.type = "button";
        cancelBtn.className = "btn btn-secondary";
        cancelBtn.textContent = "Cancelar";
        cancelBtn.addEventListener("click", () => {
          state.confirmRevokeId = null;
          renderDevicesList();
        });
        actions.appendChild(cancelBtn);
      }

      const revokeBtn = document.createElement("button");
      revokeBtn.type = "button";
      revokeBtn.className = isConfirming ? "btn btn-danger" : "btn btn-danger-ghost";
      revokeBtn.textContent = isConfirming ? "Confirmar revocación" : "Revocar";
      revokeBtn.addEventListener("click", async () => {
        if (state.confirmRevokeId !== dev.device_id) {
          state.confirmRevokeId = dev.device_id;
          renderDevicesList();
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
      fragment.appendChild(row);
    });
    list.appendChild(fragment);
  }

  async function loadDevices() {
    try {
      const data = await apiRequest("/api/devices");
      state.devices = data.devices || [];
      $("devicesMessage").textContent = "";
      renderDevicesList();
    } catch (err) {
      state.devices = [];
      $("devicesList").replaceChildren();
      $("devicesEmpty").classList.add("hidden");
      setText($("devicesMessage"), "No se pudo consultar la lista de dispositivos.");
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

      $("cfgNetworkMode").value = net.dev_mode ? "dev" : "tailscale";
      $("cfgPort").value = String(net.port || 8443);
      $("cfgAutoStart").checked = Boolean(net.auto_start);

      state.discordReadyForAuth = Boolean(dc.configured && dc.has_client_secret);
      if (dc.has_oauth_tokens) {
        setPill($("cfgDiscordBadge"), "Autorizado (OAuth2)", "ok");
        setText($("cfgDiscordAuthStatus"), "Conectado y autorizado. Tokens cifrados en DPAPI.");
      } else if (dc.configured && dc.has_client_secret) {
        setPill($("cfgDiscordBadge"), "Pendiente autorizar", "warn");
        setText(
          $("cfgDiscordAuthStatus"),
          "Credenciales guardadas. Abre Discord Desktop y autoriza el permiso RPC."
        );
      } else if (dc.configured) {
        setPill($("cfgDiscordBadge"), "Falta Client Secret", "warn");
        setText(
          $("cfgDiscordAuthStatus"),
          "Añade Client Secret y guarda para habilitar la autorización RPC."
        );
      } else {
        setPill($("cfgDiscordBadge"), "Sin configurar", "muted");
        setText($("cfgDiscordAuthStatus"), "Guarda Client ID y Client Secret antes de autorizar.");
      }
      $("cfgDiscordClientId").value = "";
      $("cfgDiscordClientSecret").value = "";
      $("cfgDiscordRedirectUri").value = dc.redirect_uri || "";
      $("cfgDiscordHotkey").value = dc.stream_hotkey || "Ctrl+Shift+F9";
      $("cfgDiscordQuality").value = dc.preferred_quality || "1080p";
      $("cfgDiscordFps").value = String(dc.preferred_fps || 60);
      $("cfgDiscordStreamAudio").checked = Boolean(dc.stream_audio);

      state.spotifyReadyForAuth = Boolean(sp.configured && sp.has_client_secret);
      if (sp.has_oauth_tokens) {
        setPill($("cfgSpotifyBadge"), "Autorizado (OAuth2)", "ok");
        setText($("cfgSpotifyAuthStatus"), "Conectado y autorizado. Tokens cifrados en DPAPI.");
      } else if (sp.configured && sp.has_client_secret) {
        setPill($("cfgSpotifyBadge"), "Pendiente autorizar", "warn");
        setText(
          $("cfgSpotifyAuthStatus"),
          "Credenciales guardadas. Pulsa para abrir Spotify y autorizar en el navegador."
        );
      } else if (sp.configured) {
        setPill($("cfgSpotifyBadge"), "Falta Client Secret", "warn");
        setText(
          $("cfgSpotifyAuthStatus"),
          "Añade Client Secret y guarda para habilitar OAuth2."
        );
      } else {
        setPill($("cfgSpotifyBadge"), "Sin configurar", "muted");
        setText($("cfgSpotifyAuthStatus"), "Guarda Client ID y Client Secret antes de autorizar.");
      }
      $("cfgSpotifyClientId").value = "";
      $("cfgSpotifyClientSecret").value = "";
      $("cfgSpotifyRedirectUri").value = sp.redirect_uri || "";
      setText($("configMessage"), "");
      document.querySelectorAll(".config-form").forEach(form => form.inert = false);
    } catch (err) {
      setText($("configMessage"), "Ajustes no disponibles. Pulsa Recargar para volver a consultarlos.");
      document.querySelectorAll(".config-form").forEach(form => form.inert = true);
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

  async function authorizeDiscord() {
    if (state.discordAuthInFlight) return;
    const btn = $("btnAuthorizeDiscord");
    const defaultLabel = "Autorizar / Conectar Discord";
    state.discordAuthInFlight = true;
    if (btn) {
      btn.disabled = true;
      btn.classList.add("btn-loading");
      btn.textContent = "Autorizando Discord...";
    }
    try {
      // Si el usuario escribió credenciales nuevas sin pulsar 'Guardar Discord', persistirlas antes en DPAPI
      const pendingId = $("cfgDiscordClientId").value.trim();
      const pendingSecret = $("cfgDiscordClientSecret").value.trim();
      const pendingRedirect = $("cfgDiscordRedirectUri").value.trim();
      if (pendingId || pendingSecret) {
        const prePatch = {};
        if (pendingId) prePatch.client_id = pendingId;
        if (pendingSecret) prePatch.client_secret = pendingSecret;
        if (pendingRedirect) prePatch.redirect_uri = pendingRedirect;
        await apiRequest("/api/config", {
          method: "POST",
          body: JSON.stringify({ discord: prePatch }),
        });
        state.discordReadyForAuth = true;
      }

      if (state.discordReadyForAuth) {
        showToast("Solicitando permiso RPC en Discord Desktop. Acepta la ventana emergente en Discord.");
      }

      const data = await apiRequest("/api/discord/authorize", { method: "POST" });
      showToast(
        data.message || (data.ok ? "Discord autorizado correctamente." : "No se pudo autorizar Discord."),
        data.ok ? "ok" : "danger"
      );
    } catch (err) {
      showToast(err.message, "danger");
    } finally {
      state.discordAuthInFlight = false;
      if (btn) {
        btn.disabled = false;
        btn.classList.remove("btn-loading");
        btn.textContent = defaultLabel;
      }
      await loadConfig();
      await refreshStatus();
    }
  }

  async function authorizeSpotify() {
    if (state.spotifyAuthInFlight) return;
    const btn = $("btnAuthorizeSpotify");
    const defaultLabel = "Autorizar / Conectar Spotify";
    state.spotifyAuthInFlight = true;
    if (btn) {
      btn.disabled = true;
      btn.classList.add("btn-loading");
      btn.textContent = "Esperando Spotify...";
    }
    try {
      // Si el usuario escribió credenciales nuevas sin pulsar 'Guardar Spotify', persistirlas antes en DPAPI
      const pendingId = $("cfgSpotifyClientId").value.trim();
      const pendingSecret = $("cfgSpotifyClientSecret").value.trim();
      const pendingRedirect = $("cfgSpotifyRedirectUri").value.trim();
      if (pendingId || pendingSecret) {
        const prePatch = {};
        if (pendingId) prePatch.client_id = pendingId;
        if (pendingSecret) prePatch.client_secret = pendingSecret;
        if (pendingRedirect) prePatch.redirect_uri = pendingRedirect;
        await apiRequest("/api/config", {
          method: "POST",
          body: JSON.stringify({ spotify: prePatch }),
        });
        state.spotifyReadyForAuth = true;
      }

      if (state.spotifyReadyForAuth) {
        showToast("Abriendo Spotify en tu navegador. Completa la autorización para finalizar.");
      }

      const data = await apiRequest("/api/spotify/authorize", { method: "POST" });
      showToast(
        data.message || (data.ok ? "Spotify autorizado correctamente." : "No se pudo autorizar Spotify."),
        data.ok ? "ok" : "danger"
      );
    } catch (err) {
      showToast(err.message, "danger");
    } finally {
      state.spotifyAuthInFlight = false;
      if (btn) {
        btn.disabled = false;
        btn.classList.remove("btn-loading");
        btn.textContent = defaultLabel;
      }
      await loadConfig();
      await refreshStatus();
    }
  }

  // ==========================================
  // Logs (/api/logs)
  // ==========================================
  async function loadLogs({ force = false } = {}) {
    if (state.logsInFlight) return;
    state.logsInFlight = true;
    try {
      const data = await apiRequest("/api/logs?limit=100");
      const lines = data.lines || [];
      const lastRaw = lines.length > 0 ? lines[lines.length - 1].raw || "" : "";
      const signature = `${lines.length}|${lastRaw}`;
      setText(
        $("logsMeta"),
        `${lines.length} eventos mostrados · ${data.log_file || "audit.log"}`
      );

      if (!force && signature === state.lastLogsSignature) {
        return;
      }
      state.lastLogsSignature = signature;

      const consoleEl = $("logsConsole");
      const prevScrollTop = consoleEl.scrollTop;
      const fragment = document.createDocumentFragment();

      if (lines.length === 0) {
        const empty = document.createElement("div");
        empty.className = "muted";
        empty.textContent = "Aún no hay entradas registradas en el log de auditoría.";
        fragment.appendChild(empty);
      } else {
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
            fragment.appendChild(row);
          });
      }

      consoleEl.textContent = "";
      consoleEl.appendChild(fragment);
      consoleEl.scrollTop = prevScrollTop;
    } catch (err) {
      setText($("logsMeta"), "Registro no disponible");
      $("logsConsole").replaceChildren();
      state.lastLogsSignature = null;
      showToast(err.message, "danger");
    } finally {
      state.logsInFlight = false;
    }
  }

  function syncLogsAutoRefresh() {
    if (state.logsTimerId !== null) {
      window.clearInterval(state.logsTimerId);
      state.logsTimerId = null;
    }
    const visible = state.activeTab === "status" && $("diagnostic").open &&
      !$("tab-logs").classList.contains("hidden") && !document.hidden;
    if (visible) loadLogs();
    if (visible && $("chkAutoRefreshLogs").checked) {
      state.logsTimerId = window.setInterval(() => {
        loadLogs();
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

    $("btnManageDevices").addEventListener("click", () => {
      activateTab("devices");
      document.querySelector('[data-tab="devices"]').focus();
    });
    $("btnHomeDiagnostic").addEventListener("click", () => {
      $("diagnostic").open = true;
      $("diagnostic").querySelector("summary").focus();
    });
    const logsButton = document.querySelector('[data-tab="logs"]');
    logsButton.addEventListener("click", () => {
      const hidden = $("tab-logs").classList.toggle("hidden");
      logsButton.setAttribute("aria-expanded", String(!hidden));
      syncLogsAutoRefresh();
    });
    $("diagnostic").addEventListener("toggle", syncLogsAutoRefresh);
    document.addEventListener("visibilitychange", syncLogsAutoRefresh);
    $("btnRetryHeader").addEventListener("click", retryServerStart);
    $("btnRetryBanner").addEventListener("click", retryServerStart);
    $("btnCheckHostUpdate").addEventListener("click", checkHostUpdate);
    $("btnApplyHostUpdate").addEventListener("click", applyHostUpdate);
    $("btnCancelHostUpdate").addEventListener("click", () => {
      state.confirmHostUpdate = false;
      syncHostUpdateButtons();
    });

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
      if (evt.key === "Tab" && !$("qrModal").classList.contains("hidden")) {
        const first = $("btnCloseQr");
        const last = $("btnDoneQr");
        if ((evt.shiftKey && document.activeElement === first) ||
            (!evt.shiftKey && document.activeElement === last)) {
          evt.preventDefault();
          (evt.shiftKey ? last : first).focus();
        }
      }
      if (evt.key === "Escape" && !$("qrModal").classList.contains("hidden")) {
        closeQrModal();
      }
    });

    $("btnRefreshDevices").addEventListener("click", loadDevices);
    $("btnReloadConfig").addEventListener("click", loadConfig);
    $("btnRefreshLogs").addEventListener("click", () => loadLogs({ force: true }));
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
      if (clientId) discordPatch.client_id = clientId;
      if (clientSecret) discordPatch.client_secret = clientSecret;
      if (redirectUri) discordPatch.redirect_uri = redirectUri;
      await saveConfigPatch({ discord: discordPatch }, "Configuración de Discord guardada.");
    });

    $("btnClearDiscord").addEventListener("click", async () => {
      await saveConfigPatch(
        { discord: { clear_credentials: true } },
        "Credenciales de Discord eliminadas."
      );
    });

    $("btnAuthorizeDiscord").addEventListener("click", authorizeDiscord);

    // Form Spotify
    $("formSpotify").addEventListener("submit", async (evt) => {
      evt.preventDefault();
      const clientId = $("cfgSpotifyClientId").value.trim();
      const clientSecret = $("cfgSpotifyClientSecret").value.trim();
      const redirectUri = $("cfgSpotifyRedirectUri").value.trim();
      if (!clientId && !clientSecret && !redirectUri) {
        showToast("Introduce Client ID, Client Secret o Redirect URI para guardar.", "danger");
        return;
      }
      const spotifyPatch = {};
      if (clientId) spotifyPatch.client_id = clientId;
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

    $("btnAuthorizeSpotify").addEventListener("click", authorizeSpotify);

  }

  document.addEventListener("DOMContentLoaded", () => {
    bindEvents();
    refreshStatus();
    syncLogsAutoRefresh();
    state.statusTimerId = window.setInterval(refreshStatus, 3000);
  });
})();
