# ManyDupes release history

## 0.18.1

- **Saved originals** no longer hangs when its list of records is missing or incomplete. It read every record from the storage one at a time before showing anything, and started over on each visit if a purge or link was running. It now reads eight at a time, shows how far it is, and goes on from there.
- Check the records on the page side by side, and spend less time looking for unfinished links before showing it.

## 0.18.0

- **Purge selected** and **Clear selected** now run on the server, in Manyfold's background worker. You can lock your computer, close the page, or be signed out, and they carry on. Open **Saved originals** again to see the progress or results. Use **Stop** to end after the current record. If the worker restarts, it picks up where it left off. Restart all of Manyfold's services after installing this version, including its workers.
- Each saved original is still checked before it is deleted, and kept if anything has changed.
- Purging no longer rewrites the list of records after each one, and a purge that was cut off no longer leaves its record under **Waiting to be purged**.

## 0.17.2

- Count linked groups saved with **Review later** in the header total again. Version 0.17.1 left them out, although they stayed in the queue.

## 0.17.1

- Show the next groups much sooner after a page is finished. ManyDupes used to look up the files of every group that was already linked, one at a time, each time it looked for groups to review. It now checks eight groups at a time and remembers the linked ones for seven days. Restoring a copy, or giving it its own storage, clears that. If files are separated outside ManyDupes, the group can take up to seven days to return to **Needs review**. **All groups** always shows it.
- Acknowledge warnings for a large page faster, and plan links with less waiting on a network share.

## 0.17.0

- **Link checked copies and keep backups** now runs on the server, in Manyfold's background worker. You can lock your computer, close the page, or be signed out, and linking carries on. Open ManyDupes again to see its progress or results. Use **Stop linking** to end it after the current copy. If the worker restarts, it picks up where it left off. Restart all of Manyfold's services after installing this version, including its workers.
- Link copies faster. Files are read and hashed four at a time ahead of linking, and most waits for the disk now overlap. Every original is still verified, and its backup saved to disk, before the copy is replaced.
- Linking, purging, and restoring wait a few seconds for another disk operation to finish before giving up.

## 0.16.4

- Show previews of 3D models in the queue again. Version 0.16.3 showed the file type, such as STL, in their place, because Manyfold names a model's preview image after the model file. ManyDupes now recognizes previews by their content.

## 0.16.3

- Show queue thumbnails faster. ManyDupes makes a small copy of each preview the first time it is shown, and keeps it in Manyfold's `tmp` folder. Browsers keep their copies too, so returning to a group needs no request. It used to fetch Manyfold's larger preview, or the original image, from the library each time.

## 0.16.2

- Plan large pages about three times faster. **Review page link plan** now checks three sets of 24 groups at a time.
- Load thumbnails a few at a time, starting with the rows on screen, and pause them during bulk actions. Scrolling a large page used to request hundreds, which held up everything else.
- Show the number of groups left without waiting for the size of the saved originals, and say so when the groups cannot be counted.

## 0.16.1

- Load **Needs review** much faster once many groups are finished, above all when filtering to a large folder. Skipping finished groups used to repeat a slow query for every 480 of them, and PostgreSQL chose a poor plan for the folder filter.
- **Review page link plan** no longer competes with the page’s own background checks. They pause during bulk actions and continue afterwards. If no groups have loaded yet, the plan waits for the first ones.
- Check files for the queue and link plans with fewer lookups, which helps when libraries are on a network share.
- Linking copies no longer slows down as saved originals build up. The list of records is written once per request instead of twice per copy.

## 0.16.0

- Choose how many groups to show at once with **Groups per page**: 24, 50, 100, 250, 500, or 1,000. The default is still 24, and each browser remembers its own choice.
- Bulk actions cover every group on the page at any size. Large pages are checked and acknowledged 24 groups at a time, with progress shown, so a big page does not run into request time limits. If one of those requests fails, the finished groups stay finished and the message says so.
- Page link plans stay valid for 12 hours instead of 30 minutes, because linking a large page can take longer than that. Every file is still checked again just before it is linked.

## 0.15.5

- Recognize saved originals and linked copies after the share holding them is mounted again. Network and FUSE shares can get a new device number each time they are mounted, while their inode numbers stay the same. ManyDupes used to require both to match, so every record made before a remount needed attention, and purging or restoring it failed. It now accepts a new device number when the inode number matches and the file is on the same share as the restore folder.
- Opening **Saved originals** marks every finished link as linked in one pass, so they move to **Waiting to be purged** together. Earlier versions did this only for the records on the page.

## 0.15.4

- **Needs attention** now shows what ManyDupes found on disk. A summary groups the records by how their library file and saved original compare with what each record expected. Each record that needs review shows the same details, including the file identities it recorded and found. It reads file details only, never file contents, and stops after 15 seconds on very large lists.

## 0.15.3

- **Clear selected** now also handles records where linking stopped after the original was saved but before the copy was replaced. Their saved original is the same file that is still in your library, so clearing removes that extra link and the record. Nothing is lost.
- Records where linking finished but the last update was lost move to **Waiting to be purged** once you view them, so you can purge them with the others.
- **Select all on this page** is hidden when nothing on the page can be selected. Before, it unchecked itself.
- A link that fails before the copy is replaced no longer leaves its saved original and record behind.

## 0.15.2

- Clear the records under **Needs attention** that have nothing saved, one at a time or with **Clear selected**. Earlier versions left one of these behind each time linking a copy failed before its original was saved, and the page offered no action for them. Clearing removes only the record and refuses any record that still holds a saved original.
- A link that fails before its original is saved no longer leaves a record behind.
- Explain what to check for records whose files changed outside ManyDupes.

## 0.15.1

- **Saved originals** loads quickly again with thousands of saved originals. It used to check every record's files on disk each time it opened, which could time out on network storage. Now it reads a list of records kept in the restore folder and checks only the records on the page. The purge total in the queue header uses the same list.
- Tabs sort records by their last recorded state. A record whose files changed outside ManyDupes shows what needs review when you view it, and purging still checks every file first.
- The total waiting to be purged now uses the space each original used when it was linked. It is still an upper bound.

## 0.15.0

- Open the purge page from **Review and purge** in the queue header, and from the results after you link copies.
- Rename **Restore backups** to **Saved originals**, because you both restore and purge there.
- Show about how many pages are left to review with the current filters.
- Say in link plans that space is freed once you purge the saved originals. The plan for a single group now shows its total too.

## 0.14.0

- Purge several saved originals at once from **Restore backups**, including every one older than 7, 30, or 90 days. Records are split into waiting, needs attention, and finished, and long lists are paged.
- Open **Needs review** quickly in libraries with many finished groups. The server now skips them, where the browser used to download and discard them.
- Compare a group as one shared preview and a compact list of copies. Less common actions moved into **More** menus.
- **Keep all copies** on a group now also acknowledges its open Manyfold warnings, like the bulk action. The queue then moves on to the next group.
- Sort by estimated savings by default. Show thumbnails and savings in the queue, totals in the header, and savings in the page link plan.
- Filter the queue by file type.
- Link large groups over several short requests with progress, and hash the keeper once per request.
- Keep reviews when a model is renamed or its preview or support flags change. Existing reviews carry over.
- Cache the stylesheet and scripts, and list folders only when you use the filters.
- Add controller and browser tests. Declare compatibility through Manyfold 0.156.

## 0.13.2

- Update the queue as soon as you choose a library, folder, or sort order. Previously, a page link plan could use the unfiltered queue if you had not clicked **Filter**.
- Explain that comparisons and page link plans include copies outside the current filter.

## 0.13.1

- List only top-level folders in the folder filter, so large libraries load it quickly. Filtering by a folder adds the folders directly inside it.
- Keep the page link plan button available after it is used on a page with no groups.

## 0.13.0

- Filter the review queue with a folder dropdown scoped to the selected library. A folder selection includes its subfolders.
- Show the ManyDupes page title in the browser tab on Manyfold 0.156 and later.
- Check that release ZIPs contain the folder entries Manyfold needs to install the plugin.

## 0.12.0

- Keep every copy and acknowledge open duplicate warnings for all groups currently shown in the review queue in one action.

## [0.11.3](https://github.com/truffshuff/manydupes/releases/tag/v0.11.3)

- Fetch a fresh queue or comparison when returning to ManyDupes through browser history.
- Reload expanded comparisons and discard previous bulk results when starting a new plan.

## [0.11.2](https://github.com/truffshuff/manydupes/releases/tag/v0.11.2)

- Show how many groups were checked, how many can link, and how many are selected. Link progress uses the selected group count.
- Acknowledge copies with or without a native Manyfold warning in bulk, including PDFs and images.

## [0.11.1](https://github.com/truffshuff/manydupes/releases/tag/v0.11.1)

- Show a stacked-copy icon above the ManyDupes label in the Manyfold navigation bar.

## [0.11.0](https://github.com/truffshuff/manydupes/releases/tag/v0.11.0)

- Rename the plugin to ManyDupes and add a new icon above the queue title.
- Add the plugin homepage, locale entries for the new branding, and automated development checks.

## [0.10.1](https://github.com/truffshuff/manydupes/releases/tag/v0.10.1)

- Acknowledge open Manyfold warnings across the groups with zero eligible targets in a page link plan.

## [0.10.0](https://github.com/truffshuff/manydupes/releases/tag/v0.10.0)

- Choose keepers across a page by left copy, right copy, shortest path, fewest folders, or alphabetical path.
- Review a page-wide plan with eligible targets selected, then link them with retained originals and individual results.

## [0.9.4](https://github.com/truffshuff/manydupes/releases/tag/v0.9.4)

- Keep checksum groups with active Manyfold duplicate warnings in **Needs review**, including groups already linked or marked reviewed.
- Acknowledge a group’s open Manyfold warnings in one action. The Problems shortcut opens active duplicate warnings.

## [0.9.3](https://github.com/truffshuff/manydupes/releases/tag/v0.9.3)

- Verify live files and retained originals across link and rename operations when filesystem link counts or change times are delayed.
- Include the affected path when a verified file or its attributes change during a storage operation.

## [0.9.2](https://github.com/truffshuff/manydupes/releases/tag/v0.9.2)

- Show the first page of the duplicate queue from the Manyfold index. Check live link status for the displayed groups after the page loads.
- Refill the queue without scanning backup history. Calculate indexed savings only when that sort is selected.

## [0.9.1](https://github.com/truffshuff/manydupes/releases/tag/v0.9.1)

- Open comparison cards without scanning backup manifests, checking the live file paths, or waiting for legacy browser reviews to import.
- Choose a keeper and open the whole-group hard-link plan in one click. Confirm selected copies and automatically handle their applicable Manyfold warnings in the same action.
- Find the independent-copy action alongside linked copies in the plan and results.

## [0.9.0](https://github.com/truffshuff/manydupes/releases/tag/v0.9.0)

- Set a keeper directly from its comparison card. Review every eligible copy in the group in one plan, with the option to keep individual copies independent.
- Keep per-copy acknowledgments on the cards and show separate outcomes for newly linked files, already-shared files, and failures.
- Identify retained originals when a filesystem error interrupts a link.

## [0.8.1](https://github.com/truffshuff/manydupes/releases/tag/v0.8.1)

- Clarified installation, review persistence, bulk warning acknowledgment, and the difference between indexed size estimates and space that purging can reclaim.
- Documented how to find the independent-copy action and added this release history. Plugin behavior is the same as in 0.8.0.

## [0.8.0](https://github.com/truffshuff/manydupes/releases/tag/v0.8.0)

- Link multiple targets to one keeper, with a separate retained original and result for each target.
- Show collection memberships and save reviews per Manyfold account. Import matching browser reviews on upgrade.
- Sort by indexed estimates, show the space held by retained originals, and give a linked copy its own storage.

## [0.7.1](https://github.com/truffshuff/manydupes/releases/tag/v0.7.1)

- Show acknowledgment progress above the comparison and put the group action below the cards.
- Use **Review hard-link plan** to see the backup path and estimate before confirming a link.

## [0.7.0](https://github.com/truffshuff/manydupes/releases/tag/v0.7.0)

- Bring later groups into **Needs review** as you finish the current page.

## [0.6.0](https://github.com/truffshuff/manydupes/releases/tag/v0.6.0)

- Acknowledge individual copies or the whole group, including files of any indexed type. Save acknowledgments for copies without native warnings in the browser.

## [0.5.0](https://github.com/truffshuff/manydupes/releases/tag/v0.5.0)

- Show a card for each copy on the current comparison page and keep the chosen pair visible when paging through larger groups.

## [0.4.0](https://github.com/truffshuff/manydupes/releases/tag/v0.4.0)

- Add the **Needs review** and **All groups** views. Save **Mark reviewed** and **Keep all copies** decisions in the browser.

## [0.3.1](https://github.com/truffshuff/manydupes/releases/tag/v0.3.1)

- Fix HTTP 406 errors when opening a comparison or submitting a comparison action.

## [0.3.0](https://github.com/truffshuff/manydupes/releases/tag/v0.3.0)

- Link verified copies while retaining restorable originals outside the libraries. Restore or explicitly purge originals from **Restore backups**.

## [0.2.0](https://github.com/truffshuff/manydupes/releases/tag/v0.2.0)

- Expand comparisons in the queue with the Collection Browser theme, review native Manyfold warnings, and estimate savings for a selected copy.

## [0.1.0](https://github.com/truffshuff/manydupes/releases/tag/v0.1.0)

- Compare indexed checksum groups across libraries, inspect previews, verify stored attachments, and save browser review decisions.
