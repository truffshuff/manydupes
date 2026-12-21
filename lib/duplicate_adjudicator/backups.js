(() => {
  const page = document.querySelector("[data-backups]");
  const filter = page?.querySelector("[data-backup-filter]");
  filter?.addEventListener("change", () => filter.requestSubmit());

  const target = location.hash.startsWith("#backup-") && document.getElementById(location.hash.slice(1));
  const details = target && target.querySelector("details");
  if (details) details.open = true;

  const form = page?.querySelector("[data-purge-form]");
  if (!form) return;

  const sizes = new Map(JSON.parse(form.dataset.purgeChoices));
  const choices = [...page.querySelectorAll("[data-purge-choice]")];
  const selectPage = form.querySelector("[data-select-page]");
  const selectAll = form.querySelector("[data-select-all]");
  const confirmation = form.querySelector("[data-purge-confirm]");
  const submit = form.querySelector('[type="submit"]');
  const status = form.querySelector("[data-purge-status]");
  const errors = form.querySelector("[data-purge-errors]");
  // Purge deletes saved originals. Clear removes records that have nothing saved.
  const clearing = form.dataset.mode === "clear";
  let busy = false;

  function formatBytes(bytes) {
    const units = ["Bytes", "KB", "MB", "GB", "TB"];
    const unit = bytes > 0 ? Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1) : 0;
    return `${Number((bytes / 1024 ** unit).toPrecision(3))} ${units[unit]}`;
  }

  function pluralBackups(count) {
    const noun = clearing ? "record" : "backup";
    return `${count} ${noun}${count === 1 ? "" : "s"}`;
  }

  function selected() {
    if (selectAll?.checked) return [...sizes.keys()];
    return choices.filter((choice) => choice.checked).map((choice) => choice.value);
  }

  function update() {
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
    if (!busy) {
      const bytes = ids.reduce((total, id) => total + sizes.get(id), 0);
      const size = clearing ? "" : ` · up to ${formatBytes(bytes)}`;
      status.textContent = ids.length ? `${pluralBackups(ids.length)} selected${size}` : "";
    }
  }

  async function purge(id) {
    const response = await fetch(form.dataset.purgeUrl.replace("ID", id), {
      method: "POST",
      credentials: "same-origin",
      headers: { Accept: "application/json", "X-CSRF-Token": form.dataset.csrf },
      body: new URLSearchParams({ confirm: "1" })
    });
    if (response.redirected) throw new Error("Reload this page and sign in again.");
    const result = await response.json().catch(() => ({}));
    if (!response.ok) throw new Error(result.error || `Manyfold returned HTTP ${response.status}.`);
    return result.bytes;
  }

  async function purgeSelected() {
    const ids = selected();
    if (busy || !confirmation.checked || !ids.length) return;

    busy = true;
    update();
    errors.replaceChildren();
    errors.hidden = true;
    let purged = 0;
    let released = 0;
    for (const [index, id] of ids.entries()) {
      status.textContent = `Checking and ${clearing ? "clearing" : "purging"} ${index + 1} of ${ids.length}…`;
      try {
        released += await purge(id);
        purged++;
        sizes.delete(id);
        document.getElementById(`backup-${id}`)?.remove();
      } catch (error) {
        const item = document.createElement("li");
        const name = document.getElementById(`backup-${id}`)?.querySelector("h2")?.textContent.trim() || id;
        item.textContent = `${name} · ${error.message}`;
        errors.append(item);
        errors.hidden = false;
      }
    }

    for (let index = choices.length - 1; index >= 0; index--) {
      if (!choices[index].isConnected) choices.splice(index, 1);
      else choices[index].checked = false;
    }
    if (selectAll) selectAll.checked = false;
    confirmation.checked = false;
    busy = false;
    update();
    const failed = ids.length - purged;
    const done = clearing ? `Cleared ${pluralBackups(purged)}.` : `Purged ${pluralBackups(purged)} · up to ${formatBytes(released)} released.`;
    status.textContent = done +
      (failed ? ` ${pluralBackups(failed)} kept.` : "");
    // Show the next page of saved originals. Keep this page if there are errors to read.
    if (!failed && sizes.size) location.reload();
  }

  for (const choice of choices) choice.hidden = false;
  // Records on this page may all need individual review. Selecting matches on other pages still works.
  selectPage.closest("label").hidden = !choices.length;
  if (!choices.length && !selectAll) return;
  selectPage.addEventListener("change", () => {
    for (const choice of choices) choice.checked = selectPage.checked;
  });
  selectAll?.addEventListener("change", () => {
    if (!selectAll.checked) for (const choice of choices) choice.checked = false;
  });
  page.addEventListener("change", update);
  form.addEventListener("submit", (event) => {
    event.preventDefault();
    purgeSelected();
  });
  window.addEventListener("beforeunload", (event) => {
    if (busy) event.preventDefault();
  });
  form.hidden = false;
  update();
})();
