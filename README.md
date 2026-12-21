# ManyDupes

ManyDupes is a standalone plugin for Manyfold administrators. It compares files that share an indexed SHA-512 checksum, including files with different names or extensions. It targets Manyfold 0.154.4 and subsequent 0.154.x patches. It uses your existing administrator session and needs no additional gems, services, or database migrations.

## Install or upgrade

1. From the GitHub release, download the asset named `duplicate_adjudicator.zip`. [GitHub releases](https://github.com/truffshuff/manydupes/releases)
2. Sign in as a Manyfold administrator, upload the ZIP in **Settings → Plugins**, and restart Manyfold. Keep the asset filename when upgrading, including when upgrading from Duplicate Adjudicator, so it replaces the existing plugin and uses the same saved reviews and backups.
3. Open **ManyDupes** in the navigation bar or visit `/duplicate_adjudicator/` relative to your Manyfold root.

For a manual install, extract the ZIP into your configured plugin directory. The resulting layout is `<plugins>/duplicate_adjudicator/duplicate_adjudicator.gemspec`. Use a persistent, writable plugin directory. The defaults are `/usr/src/app/plugins` for standard Docker images and `/config/plugins` for Solo. Use your configured `PLUGINS_PATH` if you set one. [Manyfold plugin installation guide](https://manyfold.app/sysadmin/plugins)

### Before you update Manyfold

Some update methods replace the whole Manyfold application folder, including its default `plugins` folder. The Proxmox community-scripts updater does this. It removes every installed plugin and, in the default location, your saved ManyDupes reviews. Retained originals in the restore folder are stored separately.

- Copy the `plugins` folder somewhere outside the application folder before updating, including the hidden `.duplicate-adjudicator-reviews` folder. After the update, copy it back, make sure the Manyfold user owns it, and restart Manyfold.
- To keep reviews out of the application folder permanently, set `DUPLICATE_ADJUDICATOR_REVIEW_ROOT` as described in [Save reviews across browsers](#save-reviews-across-browsers). Move any existing reviews there first.
- If you have already updated a community-scripts installation, look for `/opt/manyfold_<version>_backup.tar.gz`. The updater saves the previous application folder there, including `app/plugins`.

If `/duplicate_adjudicator/` returns a 404 after an update, the plugin is no longer installed.

## Review a group

- Choose a library and use the **Folder** dropdown to include that folder and its subfolders. The dropdown lists top-level folders. Choosing a library, folder, or sort order updates the queue right away. Once a folder is selected, the dropdown also lists the folders directly inside it, so you can narrow the queue one level at a time. The text search still matches filenames, folder paths, and model names. A matching copy brings the whole checksum group into view, including copies in other folders and libraries. Page link plans include those copies too.
- Click **Open for review** to expand the group. Every copy on the current page has a card with its preview, path, size, roles, and visible collection memberships. Click **Choose keeper and review links** on the copy you want to keep. The keeper stays visible as you page through larger groups. A shared-path badge identifies duplicate records that reference the same indexed path within one library.
- Use **Verify checksum** to hash the stored attachment, up to 64 MiB per copy. Use the file and model links to inspect each copy in Manyfold.
- **Needs review** hides groups you finish and brings later groups forward to fill the page. Groups with an active Manyfold duplicate warning stay visible until that warning is acknowledged or clears. The queue checks which copies already share storage after it displays the first page. Linking part of a group leaves its remaining independent copies eligible for review. Use **All groups** to revisit completed groups.
- Choose **Mark reviewed** or **Keep all copies** to hide a group when you collapse it. **Review later** keeps it in the queue. A change to the indexed group resets saved decisions and acknowledgments for copies without a native warning.
- Use **Acknowledge copy** on an individual card. The progress count at the top covers every indexed copy, regardless of extension. Acknowledging an existing warning updates Manyfold’s **Problems** screen. Copies without a native warning are acknowledged in your plugin review history. Warnings in progress remain visible while Manyfold processes them. To acknowledge all open native warnings in a group, use **Acknowledge Manyfold warnings** below the comparison. Use **Reopen copy** on a card to reverse an acknowledgment. The **Manyfold duplicate warnings** shortcut opens the native list of active duplicate warnings, including warnings without a matching checksum group in this queue.

**Largest estimated savings** sorts by the total indexed size of each group after subtracting its largest copy. This estimate uses indexed sizes and can include copies that already share storage. Use **Review hard-link plan** for filesystem eligibility and an estimate for the selected targets.

### Save reviews across browsers

Review decisions and acknowledgments for copies without a native warning follow your Manyfold account. By default, the plugin stores them in `.duplicate-adjudicator-reviews` inside the plugin directory, alongside the `duplicate_adjudicator` folder. Set `DUPLICATE_ADJUDICATOR_REVIEW_ROOT` to persist them elsewhere. The chosen directory’s parent must already exist and be writable by Manyfold.

When you first open the upgraded plugin in a browser that has older reviews, it imports decisions for matching indexed groups that have no saved server decision.

## Link copies and retain an original

A hard link keeps both Manyfold paths, filenames, and collection entries while sharing the stored bytes. Edits made in place affect all linked copies. The files and the restore folder must be on the same writable filesystem mount. [Linux hard-link documentation](https://man7.org/linux/man-pages/man2/link.2.html)

The default restore folder is `/mnt/3DPrints/duplicates`, as seen by the running Manyfold service, including inside its container or LXC. The plugin creates it on the first confirmed link. To use another location, set `DUPLICATE_ADJUDICATOR_BACKUP_ROOT` to its absolute path and restart Manyfold. Keep the folder outside every configured library, with an existing parent on the same mount as the files.

1. Click **Choose keeper and review links** on the copy you want to keep. If you already selected a keeper, use **Review hard-link plan** on its card. Either action opens a plan for the entire checksum group, including copies on other pages.
2. Eligible copies start checked. Uncheck any you want to keep independent, then choose **Link selected copies and keep backups**. The plugin verifies the keeper and each target, retains each original under `<restore folder>/<batch>/files/<path relative to mount>`, and atomically replaces each selected path with a hard link. Each file keeps its original Manyfold path and name.
3. Read the results. Already-shared files, newly linked files, failures, and links whose backups need attention are reported separately. Each retained original has a link to its record.
4. Open **Restore backups** to restore or purge an original. The plugin verifies the current path and contents before acting. If the file has moved or changed, it retains the saved original for manual recovery.

The plan’s **Acknowledge keeper and linked copies** option starts checked. It updates native Manyfold duplicate warnings for those files and saves acknowledgments in ManyDupes for copies without a warning. Use the cards to acknowledge copies you choose to keep independent. Restoring an original reopens the warnings recorded by its link and any saved acknowledgment for the restored copy in your account.

Retained originals still occupy disk space. **Restore backups** estimates the space that purging can reclaim using the allocated blocks of originals that are only linked from the backup directory. Treat that total as an upper bound. Snapshots and shared blocks can reduce actual savings.

### Link multiple groups on a page

Use **Bulk actions for this page** above the queue. Choose a keeper rule and select **Review page link plan**. **Left copy** and **Right copy** use the pair that opens by default for each group. **Shortest path** uses the full library-relative filename. **Fewest folders** prefers shallower paths, and **Alphabetical path** sorts the full library-relative filename. Ties use index order.

The plan checks the groups currently shown, including their copies in other libraries. Eligible targets start checked. Expand a group to inspect or uncheck individual targets. The selected group count updates to match the group count used when you choose **Link checked copies and keep backups**. Results are listed for each copy. The next plan uses the groups currently on the page, including any that have moved forward.

Use **Acknowledge groups with no link targets** to complete the acknowledgment step for groups with zero eligible copies. The plan shows how many open Manyfold warnings and copies without warnings this will cover. This also works for PDFs and images with no native warning. The files stay in place and warnings that Manyfold is still processing stay in the queue.

Choose **Keep all copies** in the keeper rule dropdown, then select **Keep all copies and acknowledge warnings** to review every group currently shown. This keeps the existing files and storage intact, acknowledges open duplicate warnings on Manyfold’s **Problems** screen, and records copies without a warning in ManyDupes. Finished groups clear from **Needs review** as the next groups move up. Checks still in progress stay visible.

### Make a linked copy independent

In a hard-link plan or its results, find the linked copy you want to separate and select **Review independent copy**. On confirmation, the plugin uses the current right-hand bytes to create an independent file at the same path and preserves its ownership, mode, and modification time. This requires enough free space for a separate file and works after the original backup has been purged.

## Verify or remove the plugin

On a test group, confirm the counts and paths, open the available previews, and verify a known matching attachment. Check that a review decision appears in a second browser signed in with the same account. Link and restore a test pair, check both Manyfold URLs and the backup contents, and confirm the warnings on Manyfold’s **Problems** screen before and after restoring.

To remove the plugin, delete its installed folder and restart Manyfold. Restore any files and reopen any warnings you want to revert before removing the plugin. Review data and retained originals are stored separately from the installed plugin folder.

[Release history](CHANGELOG.md)

## Development checks

GitHub Actions runs the checks on Ruby 3.4. With Ruby and Node.js installed, run:

```sh
gem install standard:1.57.0 erb_lint:0.9.0 minitest:6.1.0 --no-document
standardrb
erb_lint --lint-all
ruby test/storage_operations_test.rb
ruby test/review_store_test.rb
ruby test/package_test.rb
node --check lib/duplicate_adjudicator/review.js
```

Build the release ZIP from a commit, then check it before publishing or uploading it:

```sh
mkdir -p dist
git archive --format=zip --prefix=duplicate_adjudicator/ -o dist/duplicate_adjudicator.zip HEAD
bin/check-package dist/duplicate_adjudicator.zip
```

Manyfold needs the folder entries that `git archive` includes. A ZIP without them uploads with no error, but the plugin does not load.

Put new interface text in `config/locales` and access it with Rails I18n. ManyDupes uses Manyfold’s navbar, authentication, and authorization. Its bulk comparison and warnings rely on Manyfold’s indexed files and problem records, so verify them against the target Manyfold version before widening the compatibility constraint. [Manyfold plugin development guide](https://manyfold.app/technology/plugins/plugin_basics.html)
