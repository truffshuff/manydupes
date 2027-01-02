(() => {
  const page = document.querySelector("[data-backups]");
  if (page?.querySelector("[data-backups-reading]")) {
    // The server reads the records a part at a time. Each load goes on from the last one.
    setTimeout(() => location.reload(), 500);
    return;
  }

  const filter = page?.querySelector("[data-backup-filter]");
  filter?.addEventListener("change", () => filter.requestSubmit());

  const target = location.hash.startsWith("#backup-") && document.getElementById(location.hash.slice(1));
  const details = target && target.querySelector("details");
  if (details) details.open = true;

  const panel = page?.querySelector("[data-purge-run]");
  if (!panel) return;

  const resultKey = "manydupes-purge-result";
  const title = panel.querySelector("[data-purge-run-title]");
  const progress = panel.querySelector("[data-purge-run-status]");
  const note = panel.querySelector("[data-purge-run-note]");
  const errors = panel.querySelector("[data-purge-errors]");
  const stop = panel.querySelector("[data-purge-run-stop]");
  const resume = panel.querySelector("[data-purge-run-resume]");

  // The form is missing when nothing on this tab can be purged or cleared.
  const form = page.querySelector("[data-purge-form]");
  const sizes = new Map(JSON.parse(form?.dataset.purgeChoices || "[]"));
  const choices = form ? [...page.querySelectorAll("[data-purge-choice]")] : [];
  const selectPage = form?.querySelector("[data-select-page]");
  const selectAll = form?.querySelector("[data-select-all]");
  const confirmation = form?.querySelector("[data-purge-confirm]");
  const submit = form?.querySelector('[type="submit"]');
  const status = form?.querySelector("[data-purge-status]");
  // Purge deletes saved originals. Clear removes records that have nothing saved.
  const clearing = form?.dataset.mode === "clear";
  let busy = false;

  function formatBytes(bytes) {
    const units = ["Bytes", "KB", "MB", "GB", "TB"];
    const unit = bytes > 0 ? Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1) : 0;
    return `${Number((bytes / 1024 ** unit).toPrecision(3))} ${units[unit]}`;
  }

  function pluralRecords(count, clear) {
    return `${count} ${clear ? "record" : "backup"}${count === 1 ? "" : "s"}`;
  }

  function selected() {
    if (selectAll?.checked) return [...sizes.keys()];
    return choices.filter((choice) => choice.checked).map((choice) => choice.value);
  }

  function update() {
    if (!form) return;
    const ids = selected();
    const everything = Boolean(selectAll?.checked);
    for (const choice of choices) {
      choice.disabled = busy || everything;
      if (everything) choice.checked = true;
    }
    const checked = choices.filter((choice) => choice.checked).length;
    selectPage.checked = checked > 0 && checked === choices.length;
    selectPage.indeterminate = checked > 0 && checked < choices.length;
    selectPage.disabled = busy || everything;
    if (selectAll) selectAll.disabled = busy;
    confirmation.disabled = busy;
    submit.disabled = busy || !confirmation.checked || ids.length === 0;
    const bytes = ids.reduce((total, id) => total + sizes.get(id), 0);
    const size = clearing ? "" : ` · up to ${formatBytes(bytes)}`;
    status.textContent = ids.length && !busy ? `${pluralRecords(ids.length, clearing)} selected${size}` : "";
  }

  function clearSelection() {
    for (const choice of choices) choice.checked = false;
    if (selectAll) selectAll.checked = false;
    if (confirmation) confirmation.checked = false;
  }

  async function post(url, body) {
    const response = await fetch(url, {
      method: "POST",
      credentials: "same-origin",
      headers: { Accept: "application/json", "Content-Type": "application/json", "X-CSRF-Token": panel.dataset.csrf },
      body: JSON.stringify(body)
    });
    if (response.redirected || response.status === 401) throw new Error("Reload this page and sign in again.");
    const result = await response.json().catch(() => ({}));
    if (!response.ok) throw new Error(result.error || `Manyfold returned HTTP ${response.status}.`);
    return result;
  }

  async function startPurge() {
    const ids = selected();
    if (busy || !confirmation.checked || !ids.length) return;

    busy = true;
    update();
    try {
      const { run } = await post(panel.dataset.startUrl, { ids, mode: form.dataset.mode, confirm: "1" });
      clearSelection();
      watchRun(run);
    } catch (error) {
      busy = false;
      update();
      status.textContent = error.message;
    }
  }

  async function changeRun(button, url, id) {
    button.disabled = true;
    try {
      await post(url, { run: id });
    } catch (error) {
      progress.textContent = error.message;
    } finally {
      button.disabled = false;
    }
  }

  function reportError(result) {
    if (errors.childElementCount >= 50) return;
    const item = document.createElement("li");
    item.textContent = `${result.name || result.id} · ${result.error}`;
    errors.append(item);
    errors.hidden = false;
  }

  function removeRecord(id) {
    sizes.delete(id);
    document.getElementById(`backup-${id}`)?.remove();
    const index = choices.findIndex((choice) => choice.value === id);
    if (index >= 0) choices.splice(index, 1);
  }

  async function watchRun(id) {
    const pause = (seconds) => new Promise((resolve) => { setTimeout(resolve, seconds * 1000); });
    const waitingSince = Date.now();
    const totals = { finished: 0, failed: 0, bytes: 0 };
    let from = 0;
    let ended = false;
    let sawProgress = false;

    busy = true;
    update();
    errors.replaceChildren();
    errors.hidden = true;
    progress.textContent = "Checking the progress…";
    note.hidden = panel.hidden = false;
    stop.onclick = () => changeRun(stop, panel.dataset.stopUrl, id);
    resume.onclick = () => changeRun(resume, panel.dataset.resumeUrl, id);

    while (!ended) {
      let run;
      try {
        const url = new URL(panel.dataset.statusUrl, location.href);
        url.searchParams.set("run", id);
        url.searchParams.set("from", from);
        const response = await fetch(url, { credentials: "same-origin", headers: { Accept: "application/json" } });
        if (response.redirected || response.status === 401) {
          stop.hidden = resume.hidden = true;
          progress.textContent = "You have been signed out. This continues on the server. Sign in again and reload this page to see the results.";
          return;
        }
        if (response.status === 404) {
          progress.textContent = "This run is no longer available. Reload the page to see what is left.";
          break;
        }
        if (!response.ok) throw new Error("Could not check the progress.");
        run = await response.json();
      } catch {
        progress.textContent = "Could not reach Manyfold. This continues on the server. Checking again…";
        await pause(10);
        continue;
      }

      title.textContent = run.clear ? panel.dataset.clearTitle : panel.dataset.purgeTitle;
      from += run.results.length;
      for (const result of run.results) {
        if (result.error) {
          totals.failed++;
          reportError(result);
        } else {
          totals.finished++;
          totals.bytes += result.bytes;
          removeRecord(result.id);
        }
      }
      const done = Math.max(run.done, run.copies_done);
      const all = pluralRecords(run.records, run.clear);
      const over = run.state === "finished" || run.state === "stopped";
      sawProgress ||= !over;
      ended = over && !run.more;
      stop.hidden = !["waiting", "running"].includes(run.state);
      resume.hidden = run.state !== "interrupted";
      if (ended) showEnd(run, totals, sawProgress);
      else if (run.state === "running") progress.textContent = `Checked and ${run.clear ? "cleared" : "purged"} ${done} of ${all}…`;
      else if (run.state === "interrupted") {
        progress.textContent = `Interrupted after ${done} of ${all}. It continues by itself if Manyfold’s worker restarts.`;
      } else if (run.state === "waiting") {
        progress.textContent = Date.now() - waitingSince > 20000
          ? "Waiting for Manyfold’s background worker. It may be busy with other jobs. If ManyDupes was just installed or updated, restart all of Manyfold’s services, including its workers."
          : "Waiting for Manyfold’s background worker…";
      }
      if (!ended && !run.more) await pause(1);
    }

    busy = false;
    stop.hidden = resume.hidden = note.hidden = true;
    update();
  }

  function showEnd(run, totals, sawProgress) {
    const parts = [];
    if (run.state === "stopped" || run.error) parts.push(`Stopped after ${run.done} of ${pluralRecords(run.records, run.clear)}.`);
    parts.push(run.clear ? `Cleared ${pluralRecords(totals.finished, true)}.`
      : `Purged ${pluralRecords(totals.finished, false)} · up to ${formatBytes(totals.bytes)} released.`);
    if (totals.failed) parts.push(`${pluralRecords(totals.failed, run.clear)} kept.`);
    if (run.error) parts.push(run.error);
    progress.textContent = parts.join(" ");
    // Show what is left, with new totals. Keep this page if there are errors to read.
    if (!sawProgress || totals.failed || run.error) return;
    sessionStorage.setItem(resultKey, JSON.stringify([title.textContent, progress.textContent]));
    location.reload();
  }

  if (form) {
    for (const choice of choices) choice.hidden = false;
    // Records on this page may all need individual review. Selecting matches on other pages still works.
    selectPage.closest("label").hidden = !choices.length;
    form.hidden = !choices.length && !selectAll;
    selectPage.addEventListener("change", () => {
      for (const choice of choices) choice.checked = selectPage.checked;
    });
    selectAll?.addEventListener("change", () => {
      if (!selectAll.checked) for (const choice of choices) choice.checked = false;
    });
    page.addEventListener("change", update);
    form.addEventListener("submit", (event) => {
      event.preventDefault();
      startPurge();
    });
    update();
  }

  const saved = sessionStorage.getItem(resultKey);
  sessionStorage.removeItem(resultKey);
  if (panel.dataset.purgeRun) watchRun(panel.dataset.purgeRun);
  else if (saved) {
    [title.textContent, progress.textContent] = JSON.parse(saved);
    note.hidden = true;
    panel.hidden = false;
  }
})();
