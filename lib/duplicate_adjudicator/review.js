(() => {
  const review = document.querySelector("[data-review-namespace]");
  if (!review) return;

  const namespace = `manyfold-duplicate-review:v1:${review.dataset.reviewNamespace}:`;
  const keyFor = (digest) => namespace + digest;
  const copyKeyFor = (digest, copy) => `${namespace}copies:${digest}:${copy}`;
  const decisionLabels = { prefer: "Preference saved", keep: "Keep all saved", reviewed: "Reviewed", later: "Review later" };
  const refreshers = new WeakMap();

  const queue = review.querySelector("[data-review-queue]");
  const refillUrl = queue?.dataset.refillUrl;
  const pageSize = Number(queue?.dataset.pageSize);
  const requestSize = Number(queue?.dataset.requestSize);
  const pageLinks = review.querySelector("[data-page-links]");
  const pageLinkContent = pageLinks?.querySelector("[data-page-link-content]");
  const pageLinkStatus = pageLinks?.querySelector("[data-page-link-status]");
  const pageLinkPreview = pageLinks?.querySelector("[data-page-link-preview]");
  const keeperRule = pageLinkPreview?.elements.namedItem("keeper_rule");
  const pageLinkSubmit = pageLinkPreview?.querySelector('[type="submit"]');
  let pageLinkBusy = false;
  const filters = review.querySelector("[data-queue-filters]");
  const nextPage = review.querySelector("[data-queue-next]");
  const queueLoading = review.querySelector("[data-queue-loading]");
  const queueError = review.querySelector("[data-queue-error]");
  const queueEmpty = review.querySelector("[data-queue-empty]");
  const queueNotice = review.querySelector("[data-queue-notice]");
  const queueSummary = review.querySelector("[data-queue-summary]");
  let summaryTimer;
  let nextAfter = queue?.dataset.nextAfter;
  let bufferedRows = [];
  let checkingQueueLinks = Boolean(queue?.dataset.linkCheckUrl);
  let linkCheck;
  let fillingQueue = null;
  let queueFailed = false;

  function readDecision(digest) {
    try {
      const raw = localStorage.getItem(keyFor(digest));
      return raw ? JSON.parse(raw) : null;
    } catch {
      return null;
    }
  }

  function browserAcknowledgments(digest, fingerprint, copies) {
    try {
      return new Set(copies.filter((copy) => localStorage.getItem(copyKeyFor(digest, copy)) === fingerprint));
    } catch {
      return new Set();
    }
  }

  function copyProgress(element, digest, fingerprint) {
    const state = JSON.parse(element.dataset.copyProgress || "null");
    if (!state) return { total: 0, acknowledged: 0, open: 0, inProgress: 0, browserCopies: new Set() };

    const saved = savedReview(element);
    const browserCopies = saved
      ? new Set(saved.fingerprint === fingerprint ? state.unwarned.filter((id) => saved.copies.includes(id)) : [])
      : browserAcknowledgments(digest, fingerprint, state.unwarned);
    return {
      total: state.total,
      acknowledged: state.acknowledged + browserCopies.size,
      open: state.open,
      inProgress: state.in_progress,
      browserCopies
    };
  }

  function savedReview(element) {
    return JSON.parse(element.dataset.savedReview || "null");
  }

  function reviewDecision(element, digest) {
    const state = savedReview(element);
    if (!state) return readDecision(digest);
    return state.decision ? { ...state.decision, fingerprint: state.fingerprint } : null;
  }

  async function importBrowserReviews() {
    const importedKey = namespace + "imported";
    try {
      if (localStorage.getItem(importedKey)) return;
      const byDigest = new Map();
      const obtain = (digest, fingerprint) => {
        const key = digest + fingerprint;
        if (!byDigest.has(key)) byDigest.set(key, { digest, fingerprint, copies: [] });
        return byDigest.get(key);
      };
      for (const key of Object.keys(localStorage)) {
        if (!key.startsWith(namespace)) continue;
        const parts = key.slice(namespace.length).split(":");
        if (/^[0-9a-f]{128}$/.test(parts[0])) {
          const decision = readDecision(parts[0]);
          if (decision?.fingerprint) obtain(parts[0], decision.fingerprint).decision = decision;
        } else if (parts[0] === "copies" && /^[0-9a-f]{128}$/.test(parts[1]) && parts[2]) {
          const fingerprint = localStorage.getItem(key);
          if (fingerprint) obtain(parts[1], fingerprint).copies.push(parts[2]);
        }
      }
      const entries = Array.from(byDigest.values());
      for (let offset = 0; offset < entries.length; offset += 50) {
        const response = await fetch(review.dataset.importUrl, {
          method: "POST",
          credentials: "same-origin",
          headers: { Accept: "text/html", "X-CSRF-Token": review.dataset.importCsrf },
          body: new URLSearchParams({ reviews: JSON.stringify(entries.slice(offset, offset + 50)) })
        });
        if (!response.ok || response.redirected) return;
      }
      localStorage.setItem(importedKey, "1");
    } catch {
      // Local review decisions remain available if the import cannot finish.
    }
  }

  function refreshCopyReviews(comparison, digest, fingerprint) {
    const progress = copyProgress(comparison, digest, fingerprint);
    const row = comparison.closest("[data-review-digest]");
    const linked = comparison.dataset.linkComplete ||
      (row?.dataset.fingerprint === fingerprint ? row.dataset.linkComplete : null);
    comparison.querySelector("[data-copy-acknowledgment-count]").textContent = linked === "true"
      ? "All copies linked" : `${progress.acknowledged} of ${progress.total} copies acknowledged`;
    for (const card of comparison.querySelectorAll('[data-copy-id][data-warning-state=""]')) {
      const acknowledged = progress.browserCopies.has(card.dataset.copyId);
      card.querySelector("[data-copy-warning-status]").textContent =
        acknowledged ? "Copy acknowledged" : "No Manyfold warning";
      const acknowledge = card.querySelector('[data-copy-warning-action="acknowledge"]');
      const reopen = card.querySelector('[data-copy-warning-action="reopen"]');
      if (acknowledge) acknowledge.hidden = acknowledged;
      if (reopen) reopen.hidden = !acknowledged;
    }
  }

  function updateQueueRow(row, comparison = row.querySelector("[data-comparison]")) {
    if (comparison) {
      if (row.dataset.fingerprint !== comparison.dataset.fingerprint) {
        row.dataset.fingerprint = comparison.dataset.fingerprint;
        row.dataset.linkComplete = "false";
        delete row.dataset.linkStatusUpdated;
      }
      row.dataset.reviewLabel = comparison.dataset.reviewLabel;
      row.dataset.copyProgress = comparison.dataset.copyProgress;
      row.dataset.savedReview = comparison.dataset.savedReview;
      if (comparison.dataset.linkComplete !== undefined) {
        row.dataset.linkComplete = comparison.dataset.linkComplete;
        row.dataset.linkStatusUpdated = "true";
      }
    }
    const { reviewDigest: digest, fingerprint } = row.dataset;
    const decision = reviewDecision(row, digest);
    const progress = copyProgress(row, digest, fingerprint);
    const acknowledgmentLabel = progress.total > 1 && progress.acknowledged === progress.total ? "All copies acknowledged" : "";
    const serverLabel = row.dataset.linkComplete === "true" ? "All copies linked"
      : row.dataset.reviewLabel || acknowledgmentLabel;
    const kind = decision?.fingerprint === fingerprint ? decision?.type : null;
    const localLabel = Object.hasOwn(decisionLabels, kind) ? decisionLabels[kind] : "";
    const warningLabel = progress.open > 0
      ? `${progress.open} Manyfold warning${progress.open === 1 ? "" : "s"} open`
      : progress.inProgress > 0 ? "Manyfold check in progress" : "";
    const complete = !warningLabel && kind !== "later" && (serverLabel || kind === "keep" || kind === "reviewed");
    const reviewLabel = kind === "later" ? localLabel : serverLabel || localLabel || (decision ? "Review again" : "");
    const status = row.querySelector("[data-queue-status]");
    status.textContent = warningLabel || reviewLabel;
    status.hidden = !status.textContent;
    row.querySelector("[data-open-label]").textContent = complete ? "Open comparison" : "Open for review";
    row.hidden = Boolean(refillUrl) && Boolean(complete) && !row.open;
  }

  function updateQueue() {
    if (!queue) return;

    for (const row of [...queue.children]) {
      updateQueueRow(row);
      if (row.hidden) row.remove();
    }
    if (!refillUrl) return;

    while (bufferedRows.length > 0) {
      const row = bufferedRows[0];
      updateQueueRow(row);
      if (!row.hidden && queue.childElementCount >= pageSize) break;

      bufferedRows.shift();
      if (!row.hidden) {
        initializeQueueRow(row);
        queue.append(row);
      }
    }

    if (nextPage) {
      const lastRow = queue.lastElementChild;
      const hasNext = bufferedRows.length > 0 || (checkingQueueLinks && nextAfter);
      nextPage.hidden = !lastRow || !hasNext;
      if (!nextPage.hidden) {
        const url = new URL(queue.dataset.pageUrl, location.href);
        url.searchParams.set("after", lastRow.dataset.queueCursor);
        nextPage.href = url.href;
      }
    }

    const moreToCheck = Boolean(nextAfter) && bufferedRows.length === 0;
    queueEmpty.hidden = queue.childElementCount > 0 || moreToCheck || queueFailed;
    queueLoading.hidden = !moreToCheck || queueFailed || queue.childElementCount >= pageSize;
    queueError.hidden = !queueFailed;
    if (moreToCheck && !checkingQueueLinks && !fillingQueue && !queueFailed && !pageLinkBusy) fillingQueue = refillQueue();
  }

  function backupsLink(url, label) {
    const link = document.createElement("a");
    link.href = url;
    link.textContent = label;
    return link;
  }

  async function loadSummary() {
    try {
      const response = await fetch(queueSummary.dataset.summaryUrl, { credentials: "same-origin", headers: { Accept: "application/json" } });
      if (!response.ok || response.redirected) return;
      const { groups, pages, savings, purge } = await response.json();
      queueSummary.textContent = [groups, pages, savings].filter(Boolean).join(" · ");
      if (purge) queueSummary.append(" · ", backupsLink(queueSummary.dataset.backupsUrl, purge));
    } catch {
      // The queue works without its totals.
    }
  }

  function refreshSummary() {
    if (!queueSummary) return;
    clearTimeout(summaryTimer);
    summaryTimer = setTimeout(loadSummary, 1500);
  }

  // Large pages are checked and changed over several requests, so no single one runs for too long.
  function inBatches(items) {
    const batches = [];
    for (let start = 0; start < items.length; start += requestSize) batches.push(items.slice(start, start + requestSize));
    return batches;
  }

  async function checkQueueLinks() {
    checkingQueueLinks = true;
    linkCheck = new AbortController();
    const { signal } = linkCheck;
    try {
      for (const rows of inBatches([...queue.children].filter((row) => !row.dataset.linkChecked))) {
        if (!await checkLinkBatch(rows.filter((row) => row.isConnected), signal)) return;
        updateQueue();
      }
    } catch {
      // Keep rows available if the live storage check fails.
    } finally {
      linkCheck = null;
      checkingQueueLinks = false;
      refresh();
    }
  }

  // Bulk actions check the same files, so the background check stops for them and continues afterwards.
  function startBulkAction() {
    pageLinkBusy = true;
    linkCheck?.abort();
    updatePageLinkButton();
  }

  function finishBulkAction() {
    pageLinkBusy = false;
    updatePageLinkButton();
    if (checkingQueueLinks) return;
    if (queue.querySelector(":scope > [data-review-digest]:not([data-link-checked])")) checkQueueLinks();
    else updateQueue();
  }

  // Returns false if the check failed.
  async function checkLinkBatch(rows, signal) {
    if (!rows.length) return true;
    const body = new URLSearchParams();
    for (const row of rows) body.append("digests[]", row.dataset.reviewDigest);
    const response = await fetch(queue.dataset.linkCheckUrl, {
      method: "POST",
      credentials: "same-origin",
      headers: { Accept: "application/json", "X-CSRF-Token": review.dataset.importCsrf },
      body,
      signal
    });
    if (!response.ok || response.redirected) return false;

    const statuses = await response.json();
    for (const row of rows) {
      row.dataset.linkChecked = "true";
      const status = statuses[row.dataset.reviewDigest];
      if (!row.isConnected || row.dataset.linkStatusUpdated || status?.fingerprint !== row.dataset.fingerprint) continue;
      row.dataset.linkComplete = String(status.linked);
    }
    return true;
  }

  async function refillQueue() {
    fillingQueue = true;
    try {
      while (nextAfter && bufferedRows.length === 0) {
        const url = new URL(refillUrl, location.href);
        url.searchParams.set("after", nextAfter);
        const response = await fetch(url, { credentials: "same-origin", headers: { Accept: "text/html" } });
        if (!response.ok || response.redirected) throw new Error("Invalid queue response.");

        const doc = new DOMParser().parseFromString(await response.text(), "text/html");
        const batch = doc.querySelector("[data-queue-refill]");
        if (!batch || (batch.dataset.nextAfter && batch.dataset.nextAfter === nextAfter)) {
          throw new Error("Queue cursor did not advance.");
        }

        bufferedRows = [...batch.children];
        // The server has already left out groups that share storage.
        for (const row of bufferedRows) row.dataset.linkChecked = "true";
        nextAfter = batch.dataset.nextAfter;
        updateQueue();
        if (pageLinkBusy && queue.childElementCount) break;
      }
    } catch {
      queueFailed = true;
    } finally {
      fillingQueue = null;
      updateQueue();
    }
  }

  function selectedPageLinks(form) {
    return [...form.querySelectorAll("[data-page-link-group]")]
      .map((group) => ({
        group,
        targets: [...group.querySelectorAll('input[name="targets[]"]:checked')].map((input) => input.value)
      })).filter(({ targets }) => targets.length);
  }

  function pluralCount(count, singular, plural = singular + "s") {
    return `${count} ${count === 1 ? singular : plural}`;
  }

  function formatBytes(bytes) {
    const units = ["Bytes", "KB", "MB", "GB", "TB"];
    const unit = bytes > 0 ? Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1) : 0;
    return `${Number((bytes / 1024 ** unit).toPrecision(3))} ${units[unit]}`;
  }

  function updatePageLinkButton() {
    pageLinkSubmit.value = keeperRule.value === "keep_all" ? "Keep all copies and acknowledge warnings" : "Review page link plan";
    pageLinkSubmit.disabled = pageLinkBusy;
    keeperRule.disabled = pageLinkBusy;
    for (const control of filters?.elements || []) control.disabled = pageLinkBusy;
    const warnings = pageLinkContent.querySelector('[data-page-warning-apply] button[name="confirm"]');
    if (warnings) warnings.disabled = pageLinkBusy;
    const form = pageLinkContent?.querySelector("[data-page-link-apply]");
    const apply = form?.querySelector('button[name="confirm"]');
    if (!apply) return;
    const groups = selectedPageLinks(form);
    const copies = groups.reduce((total, { targets }) => total + targets.length, 0);
    const summary = form.querySelector("[data-page-link-selected]");
    const bytes = [...form.querySelectorAll('input[name="targets[]"]:checked')]
      .reduce((total, input) => total + Number(input.dataset.bytes), 0);
    const savings = bytes ? ` Frees up to ${formatBytes(bytes)} once you purge the saved originals.` : "";
    if (summary) summary.textContent = `${pluralCount(copies, "copy", "copies")} selected in ${pluralCount(groups.length, "group")}.${savings}`;
    apply.disabled = pageLinkBusy || !copies || apply.closest("fieldset").disabled;
  }

  function initializeFilters() {
    const library = filters.elements.namedItem("library");
    const folder = filters.elements.namedItem("folder");

    filters.addEventListener("change", (event) => {
      if (!event.target.matches("select")) return;
      if (event.target === library) folder.value = "";
      filters.requestSubmit();
      if (!pageLinks) return;
      // Bulk actions must not run on the old groups while the filtered queue loads.
      pageLinkBusy = true;
      updatePageLinkButton();
    });

    // Listing folders reads every model path, so wait until the filters are about to be used.
    // Touch screens give no warning before the list opens.
    let requested = false;
    const load = () => {
      if (requested) return;
      requested = true;
      loadFolders(library, folder);
    };
    if (matchMedia("(hover: none)").matches) load();
    filters.addEventListener("pointerenter", load);
    filters.addEventListener("focusin", load);
  }

  async function loadFolders(library, folder) {
    const url = new URL(folder.dataset.folderOptionsUrl, location.href);
    if (library.value) url.searchParams.set("library", library.value);
    if (folder.value) url.searchParams.set("folder", folder.value);

    folder.options[0].textContent = "All folders (loading…)";
    try {
      const response = await fetch(url, { credentials: "same-origin", headers: { Accept: "application/json" } });
      if (!response.ok || response.redirected) throw new Error("Could not load folders.");
      const paths = await response.json();

      const selected = folder.value;
      const options = document.createDocumentFragment();
      options.append(new Option("All folders", ""));
      for (const path of paths) options.append(new Option(path, path));
      if (selected && !paths.includes(selected)) options.append(new Option(selected, selected));
      folder.replaceChildren(options);
      folder.value = selected;
    } catch {
      folder.options[0].textContent = "All folders (list unavailable)";
    }
  }

  async function pageLinkRequest(url, body, accept) {
    const response = await fetch(url, {
      method: "POST", credentials: "same-origin", body,
      headers: { Accept: accept, "X-CSRF-Token": review.dataset.importCsrf }
    });
    if (response.redirected) throw new Error("Reload the queue and sign in again.");
    return response;
  }

  function sumTotals(elements, name) {
    const totals = elements.map((element) => JSON.parse(element.dataset[name]));
    return Object.fromEntries(Object.keys(totals[0]).map((key) => [key, totals.reduce((sum, item) => sum + item[key], 0)]));
  }

  // Combines the plans of one page into the first, with the same wording as _page_link_plan.html.erb.
  function mergePagePlans([plan, ...others]) {
    if (!others.length) return plan;
    const every = (selector) => [plan, ...others].map((item) => item.querySelector(selector)).filter(Boolean);

    const totals = sumTotals(every("[data-plan-totals]"), "planTotals");
    const warningTotals = every("[data-warning-totals]");
    const [groups, ...moreGroups] = every("[data-page-link-groups]");
    const [footer] = every("[data-page-link-footer]");
    const [warnings, ...moreWarnings] = every("[data-page-warning-apply]");

    for (const more of moreGroups) groups.append(...more.children);
    if (footer) groups.after(footer);
    plan.querySelector("[data-plan-counts]").textContent =
      `Checked ${pluralCount(totals.groups, "group")}. ${pluralCount(totals.eligible, "group")} can link copies.`;
    if (totals.bytes) {
      const savings = document.createElement("strong");
      savings.textContent = `Frees up to ${formatBytes(totals.bytes)} once you purge the saved originals`;
      plan.querySelector("[data-plan-savings]").replaceChildren(savings, ".");
    }
    if (warnings) {
      const sums = sumTotals(warningTotals, "warningTotals");
      warningTotals[0].textContent = `In ${pluralCount(sums.groups, "group")} with zero eligible copies, acknowledge ` +
        `${pluralCount(sums.warnings, "Manyfold warning")} and ${pluralCount(sums.copies, "copy", "copies")} without a warning. Files stay in place.`;
      for (const more of moreWarnings) warnings.prepend(more.elements.namedItem("plan"));
      plan.querySelector("[data-page-link-apply]").before(warnings);
    }
    return plan;
  }

  async function previewPageLinks() {
    if (pageLinkBusy) return;
    pageLinkContent.replaceChildren();
    // Disabled controls are left out of form data, so read the form first.
    const fields = new FormData(pageLinkPreview);
    startBulkAction();
    if (!queue.childElementCount && nextAfter && !queueFailed) {
      pageLinkStatus.textContent = "Waiting for the first groups to load…";
      await (fillingQueue ||= refillQueue());
    }
    const rows = [...queue.children].filter((row) => !row.hidden);
    if (!rows.length) {
      finishBulkAction();
      pageLinkStatus.textContent = "There are no groups on this page.";
      return;
    }

    const plans = [];
    let checked = 0;
    pageLinkStatus.textContent = "Checking the copies on this page…";
    try {
      await reviewImport;
      for (const batch of inBatches(rows)) {
        if (rows.length > requestSize) pageLinkStatus.textContent = `Checking the copies on this page, ${checked} of ${rows.length} groups done…`;
        const body = new URLSearchParams(fields);
        for (const row of batch) body.append("digests[]", row.dataset.reviewDigest);
        const response = await pageLinkRequest(pageLinkPreview.action, body, "text/html");
        if (!response.ok) throw new Error(`Could not load the page plan (HTTP ${response.status}).`);

        const documentFragment = new DOMParser().parseFromString(await response.text(), "text/html");
        const plan = documentFragment.querySelector("[data-page-link-plan]");
        if (!plan) throw new Error("Manyfold returned an unexpected page plan.");
        if (!plan.querySelector("[data-plan-totals]")) {
          // The restore folder has a problem, which applies to every group.
          plans.splice(0, plans.length, plan);
          break;
        }
        plans.push(plan);
        checked += batch.length;
      }
      pageLinkStatus.textContent = "";
    } catch (error) {
      pageLinkStatus.textContent = plans.length
        ? `${error.message} This plan covers the first ${checked} of ${rows.length} groups.` : error.message;
    } finally {
      if (plans.length) pageLinkContent.replaceChildren(mergePagePlans(plans));
      finishBulkAction();
    }
  }

  function applyPageLinkResult(group, outcome) {
    const labels = { linked: "Linked", shared: "Already shared", failed: "Could not link", attention: "Linked, backup needs review" };
    const list = group.querySelector("[data-page-link-copy-results]");
    const summary = group.querySelector("[data-page-link-group-result]");
    const counts = { linked: 0, shared: 0, failed: 0, attention: 0 };

    for (const entry of outcome.results) {
      const item = document.createElement("li");
      item.textContent = `${entry.copy} · ${labels[entry.status]}.`;
      if (entry.message) item.append(` ${entry.message}`);
      if (entry.backup_url) {
        item.append(" ", backupsLink(entry.backup_url, "View saved original"));
      }
      list.append(item);
      counts[entry.status]++;
    }

    summary.textContent = Object.entries(counts).filter(([, count]) => count > 0)
      .map(([status, count]) => `${count} ${labels[status].toLowerCase()}`).join(" · ");
    for (const message of [outcome.notice, outcome.error]) {
      if (message) summary.append(`${summary.textContent ? " · " : ""}${message}`);
    }
    summary.hidden = false;
    list.hidden = !outcome.results.length;
    if (counts.failed || counts.attention || outcome.error) group.open = true;

    if (outcome.fingerprint) {
      updatePageLinkRow(group.dataset.pageLinkGroup, outcome);
      updateQueue();
    }
    return counts;
  }

  function updatePageLinkRow(digest, outcome) {
    const row = queue.querySelector(`:scope > [data-review-digest="${digest}"]`);
    if (row && row.dataset.fingerprint === outcome.fingerprint) {
      if (typeof outcome.linked === "boolean") {
        row.dataset.linkStatusUpdated = "true";
        row.dataset.linkComplete = String(outcome.linked);
      }
      row.dataset.copyProgress = JSON.stringify(outcome.progress);
      row.dataset.savedReview = JSON.stringify(outcome.review);
      row.dataset.reviewLabel = "";
      row.open = false;
      row.querySelector("[data-group-content]").replaceChildren();
    }
  }

  async function acknowledgePageWarnings(form, { keep = false } = {}) {
    if (pageLinkBusy) return;
    // Disabled controls are left out of form data, so read the form first.
    const fields = new FormData(form);
    const rows = keep ? [...queue.children].filter((row) => !row.hidden && row.dataset.fingerprint) : [];
    if (keep) {
      if (!rows.length) {
        pageLinkStatus.textContent = nextAfter && !queueFailed
          ? "Groups are still loading. Try again once they are listed." : "There are no groups on this page.";
        return;
      }
      pageLinkContent.replaceChildren();
    }
    // Only the groups shown at the start are changed, not the ones that move forward meanwhile.
    const batches = keep ? inBatches(rows) : [...form.querySelectorAll('input[name="plan"]')];
    const action = keep ? "Keeping all copies and acknowledging warnings" : "Acknowledging copies and Manyfold warnings";
    const totals = { warnings: 0, copies: 0, skipped: 0, kept: 0, checking: 0 };
    let done = 0;
    let failure = "";

    startBulkAction();
    try {
      await reviewImport;
      for (const batch of batches) {
        const progress = batches.length > 1 ? `, ${Math.floor(done / batches.length * 100)}% done` : "";
        pageLinkStatus.textContent = `${action}${progress}…`;
        const body = new URLSearchParams(fields);
        if (keep) {
          const current = batch.filter((row) => row.isConnected);
          for (const row of current) body.set(`groups[${row.dataset.reviewDigest}]`, row.dataset.fingerprint);
          if (!current.length) {
            done++;
            continue;
          }
        } else {
          body.set("plan", batch.value);
          body.set("confirm", "1");
        }
        const response = await pageLinkRequest(keep ? form.dataset.keepUrl : form.action, body, "application/json");
        const result = await response.json().catch(() => ({}));
        if (!response.ok || !result.groups) {
          throw new Error(result.error || `Could not acknowledge warnings (HTTP ${response.status}).`);
        }
        recordAcknowledgments(result.groups, totals);
        updateQueue();
        if (!keep) batch.remove();
        done++;
      }
      if (!keep) form.remove();
    } catch (error) {
      failure = error.message;
    } finally {
      const { warnings, copies, skipped, kept, checking } = totals;
      const skippedText = skipped ? ` Recheck ${pluralCount(skipped, "group")}.` : "";
      const keptText = keep ? `Kept all copies in ${pluralCount(kept, "group")}. ` : "";
      const checkingText = keep && checking ? ` Manyfold is still checking ${pluralCount(checking, "group")}.` : "";
      const summary = `${keptText}Acknowledged ${pluralCount(warnings, "Manyfold warning")} and ${pluralCount(copies, "copy", "copies")} without a warning.${checkingText}${skippedText}`;
      if (!failure) pageLinkStatus.textContent = summary;
      else pageLinkStatus.textContent = done ? `${summary} Stopped before finishing the page. ${failure}` : failure;
      if (done) refreshSummary();
      finishBulkAction();
    }
  }

  function recordAcknowledgments(groups, totals) {
    for (const [digest, outcome] of Object.entries(groups)) {
      if (outcome.error || outcome.notice) {
        totals.skipped++;
        const group = pageLinkContent.querySelector(`[data-page-link-group="${digest}"]`);
        if (group) {
          const summary = group.querySelector("[data-page-link-group-result]");
          summary.textContent = outcome.error || outcome.notice;
          summary.hidden = false;
          group.open = true;
        }
      }
      if (!outcome.error) {
        totals.warnings += outcome.acknowledged;
        totals.copies += outcome.copies_acknowledged || 0;
        if (!outcome.notice) totals.kept++;
        if (outcome.progress.in_progress) totals.checking++;
        updatePageLinkRow(digest, outcome);
      }
    }
  }

  async function applyPageLinks(form) {
    if (pageLinkBusy) return;
    const groups = selectedPageLinks(form);
    if (!groups.length) return;

    const acknowledge = form.querySelector('[name="acknowledge"]')?.checked;
    const fieldset = form.querySelector("[data-page-link-selection]");
    fieldset.disabled = true;
    startBulkAction();
    const totals = { linked: 0, shared: 0, failed: 0, attention: 0 };
    let interrupted = 0;
    try {
      await reviewImport;
      for (const [index, { group, targets }] of groups.entries()) {
        // Each request links copies for a limited time and returns the ones still to do.
        const outcome = { results: [] };
        let remaining = targets;
        while (remaining.length) {
          const progress = targets.length > 1 ? `, ${targets.length - remaining.length} of ${targets.length} copies done` : "";
          pageLinkStatus.textContent = `Linking group ${index + 1} of ${groups.length}${progress}…`;
          const body = new URLSearchParams({ plan: group.dataset.pageLinkToken, confirm: "1" });
          if (acknowledge) body.set("acknowledge", "1");
          for (const target of remaining) body.append("targets[]", target);
          try {
            const response = await pageLinkRequest(form.action, body, "application/json");
            const { results = [], remaining: next = [], ...state } = await response.json();
            const stalled = next.length >= remaining.length;
            Object.assign(outcome, state, { results: [...outcome.results, ...results] });
            remaining = next;
            if (outcome.error || stalled) break;
          } catch {
            outcome.error = "Could not retrieve this result. Review a fresh plan before retrying.";
            break;
          }
        }
        const counts = applyPageLinkResult(group, outcome);
        if (outcome.error) interrupted++;
        for (const status of Object.keys(totals)) totals[status] += counts[status];
      }
    } finally {
      finishBulkAction();
      const parts = [`${totals.linked} linked`];
      if (totals.shared) parts.push(`${totals.shared} already shared`);
      if (totals.failed) parts.push(`${totals.failed} failed`);
      if (totals.attention) parts.push(`${totals.attention} linked with backups to check`);
      if (interrupted) parts.push(`${interrupted} group${interrupted === 1 ? "" : "s"} to recheck`);
      refreshSummary();
      pageLinkStatus.textContent = `Finished linking ${pluralCount(groups.length, "selected group")}. ${parts.join(" · ")}.`;
      if (totals.linked) pageLinkStatus.append(" ", backupsLink(pageLinks.dataset.backupsUrl, pageLinks.dataset.backupsLabel));
    }
  }

  function initializeComparison(comparison) {
    const panel = comparison.querySelector("[data-decision-panel]");
    const { groupDigest: digest, fingerprint } = comparison.dataset;
    const status = panel?.querySelector("[data-decision-status]");
    const clear = panel?.querySelector("[data-clear-decision]");

    function refresh() {
      refreshCopyReviews(comparison, digest, fingerprint);
      if (!panel) return;
      const decision = reviewDecision(comparison, digest);
      clear.hidden = !decision;

      const label = decision?.fingerprint === fingerprint
        ? { keep: "Keeping all copies.", reviewed: "Marked reviewed.", later: "Marked for later review." }[decision.type]
        : decision ? "The indexed copies changed. Review this group again." : "";
      status.textContent = label || "";
      status.hidden = !label;
    }

    for (const preview of comparison.querySelectorAll("[data-preview]")) {
      preview.addEventListener("toggle", () => {
        const template = preview.querySelector("template");
        if (!preview.open || !template) return;
        const frame = template.content.firstElementChild.cloneNode(true);
        frame.src = frame.dataset.previewUrl;
        template.replaceWith(frame);
      });
    }

    const plan = comparison.querySelector("[data-link-plan]");
    const targets = Array.from(plan?.querySelectorAll('input[name="targets[]"]') || []);
    if (targets.length) {
      const apply = plan.querySelector('button[name="confirm"]');
      const updatePlan = () => { apply.disabled = !targets.some((target) => target.checked); };
      plan.addEventListener("change", updatePlan);
      updatePlan();
    }

    refreshers.set(comparison, refresh);
    refresh();
  }

  async function loadComparison(row, destination, { form, submitter, scrollToResult = false } = {}) {
    if (row.dataset.loading) return;
    const url = new URL(destination, location.href);
    if (url.origin !== location.origin) return;
    url.searchParams.set("inline", "1");

    const content = row.querySelector("[data-group-content]");
    const hadComparison = Boolean(content.firstElementChild);
    const status = row.querySelector("[data-load-status]");
    const retry = row.querySelector("[data-retry]");
    const method = form?.method.toUpperCase() || "GET";
    let body;
    if (form) {
      const data = new FormData(form, submitter || undefined);
      const fields = new URLSearchParams(data);
      if (method === "GET") {
        for (const [key, value] of fields) url.searchParams.set(key, value);
      } else {
        body = fields;
      }
    }

    row.dataset.loading = "1";
    content.setAttribute("aria-busy", "true");
    status.textContent = hadComparison ? "Updating comparison…" : "Loading comparison…";
    status.hidden = false;
    retry.hidden = true;

    try {
      if (method === "POST") await reviewImport;
      const response = await fetch(url, {
        method,
        body,
        cache: "no-store",
        credentials: "same-origin",
        headers: { Accept: "text/html" }
      });
      if (response.status === 409) {
        content.replaceChildren();
        status.textContent = "The indexed copies changed. Reload this comparison to review them again.";
        retry.hidden = false;
        return;
      }
      if (!response.ok || response.redirected) {
        status.textContent = response.redirected
          ? "Manyfold redirected the request. Reload the queue and sign in if prompted."
          : `Manyfold returned HTTP ${response.status}. Retry or open the comparison on its own page.`;
        retry.hidden = false;
        return;
      }

      const doc = new DOMParser().parseFromString(await response.text(), "text/html");
      const comparison = doc.querySelector("[data-comparison]");
      if (comparison?.dataset.groupDigest !== row.dataset.reviewDigest) throw new Error("Unexpected comparison response.");

      if (row.open && !row.dataset.reloadComparison) {
        content.replaceChildren(comparison);
        initializeComparison(comparison);
      } else if (method === "POST") {
        updateQueueRow(row, comparison);
      }
      updateQueue();
      status.hidden = true;
      if (method === "POST") refreshSummary();
      if (submitter?.name === "decision" && ["keep", "reviewed", "later"].includes(submitter.value)) {
        if (finishDecision(row, comparison, submitter.value)) return;
      }
      if (hadComparison && comparison.isConnected) {
        (comparison.querySelector("[data-action-result]") || comparison).focus({ preventScroll: !scrollToResult });
      }
    } catch {
      status.textContent = "Could not load the comparison. Retry or open it on its own page.";
      retry.hidden = false;
    } finally {
      delete row.dataset.loading;
      content.removeAttribute("aria-busy");
      const reload = row.dataset.reloadComparison;
      delete row.dataset.reloadComparison;
      if (reload && row.open && row.isConnected) loadComparison(row, row.dataset.groupUrl);
      else continueLinking(row, form);
    }
  }

  // Large groups are linked over several requests. Stop if one makes no progress.
  function continueLinking(row, previous) {
    const form = row.open && row.isConnected && row.querySelector("[data-link-continuation]");
    if (!form || form === previous || Number(form.dataset.done) <= Number(previous?.dataset.done || 0)) return;
    form.requestSubmit(form.querySelector('button[name="confirm"]'));
  }

  // Collapse a decided group, say what was saved, and move to the next one.
  function finishDecision(row, comparison, kind) {
    const saved = reviewDecision(comparison, row.dataset.reviewDigest);
    const progress = copyProgress(comparison, row.dataset.reviewDigest, comparison.dataset.fingerprint);
    if (!row.open || saved?.type !== kind || (kind !== "later" && (progress.open || progress.inProgress))) return false;

    const feedback = comparison.querySelector(".da-review-actions [data-action-result]")?.textContent;
    const name = row.querySelector(".da-group-name strong").textContent;
    queueNotice.textContent = `${name} · ${feedback || (kind === "later" ? "Saved for later." : "Marked reviewed.")}`;
    queueNotice.hidden = false;
    const next = row.nextElementSibling || row.previousElementSibling;
    row.open = false;
    (next?.querySelector("summary") || queueNotice).focus();
    return true;
  }

  function initializeQueueRow(row) {
    const open = () => {
      if (row.open) {
        if (!row.querySelector("[data-comparison]")) loadComparison(row, row.dataset.groupUrl);
        return;
      }

      const hadFocus = row.contains(document.activeElement);
      if (row.dataset.loading) row.dataset.reloadComparison = "true";
      row.querySelector("[data-group-content]").replaceChildren();
      updateQueue();
      if (row.hidden && hadFocus) {
        const next = review.querySelector("[data-review-digest]:not([hidden]) > summary");
        (next || review.querySelector(".da-review-views [aria-current]"))?.focus();
      }
    };
    row.addEventListener("toggle", open);
    row.querySelector("[data-retry]").addEventListener("click", () => loadComparison(row, row.dataset.groupUrl));
    if (row.open) open();
  }

  const reviewImport = importBrowserReviews();
  if (pageLinks) {
    pageLinks.hidden = false;
    updatePageLinkButton();
    pageLinks.addEventListener("submit", (event) => {
      event.preventDefault();
      if (event.target === pageLinkPreview) {
        if (keeperRule.value === "keep_all") acknowledgePageWarnings(pageLinkPreview, { keep: true });
        else previewPageLinks();
      } else if (event.target.matches("[data-page-link-apply]")) {
        applyPageLinks(event.target);
      } else if (event.target.matches("[data-page-warning-apply]")) {
        acknowledgePageWarnings(event.target);
      }
    });
    pageLinks.addEventListener("change", updatePageLinkButton);
  }
  for (const row of queue?.children || []) initializeQueueRow(row);
  review.querySelector("[data-queue-retry]")?.addEventListener("click", () => {
    queueFailed = false;
    updateQueue();
  });

  review.addEventListener("submit", (event) => {
    const form = event.target;
    const row = form.closest("[data-review-digest]");
    if (!row || !form.matches("[data-inline-form]")) return;
    event.preventDefault();
    loadComparison(row, form.action, { form, submitter: event.submitter,
      scrollToResult: form.hasAttribute("data-scroll-to-result") });
  });

  review.addEventListener("click", (event) => {
    const link = event.target.closest("[data-inline-link]");
    const row = link?.closest("[data-review-digest]");
    if (!row || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    loadComparison(row, link.href, { scrollToResult: link.hasAttribute("data-scroll-to-pair") });
  });

  function closeMenus(except) {
    for (const menu of review.querySelectorAll("[data-menu][open]")) {
      if (menu !== except) menu.open = false;
    }
  }
  document.addEventListener("click", (event) => closeMenus(event.target.closest("[data-menu]")));
  review.addEventListener("keydown", (event) => {
    const menu = event.key === "Escape" && event.target.closest("[data-menu][open]");
    if (!menu) return;
    menu.open = false;
    menu.querySelector("summary").focus();
  });

  for (const comparison of review.querySelectorAll("[data-comparison]")) initializeComparison(comparison);

  function refresh() {
    updateQueue();
    for (const comparison of review.querySelectorAll("[data-comparison]")) refreshers.get(comparison)?.();
  }

  refresh();
  if (checkingQueueLinks) checkQueueLinks();
  if (filters) initializeFilters();
  if (queueSummary) loadSummary();
  window.addEventListener("pagehide", (event) => {
    if (event.persisted) review.hidden = true;
  });
  window.addEventListener("pageshow", (event) => {
    if (event.persisted) {
      review.hidden = true;
      location.replace(review.dataset.reviewRefreshUrl);
    } else {
      refresh();
    }
  });
  window.addEventListener("storage", (event) => {
    if (event.key === null || event.key.startsWith(namespace)) refresh();
  });
})();
