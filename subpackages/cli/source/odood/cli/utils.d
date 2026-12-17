module odood.cli.utils;

private import std.stdio: writefln, writeln;
private import std.conv: to;
private import std.json: JSONValue, toJSON, JSONOptions;
private import std.logger: infof;
private import std.typecons: Nullable, nullable;
private import std.algorithm: canFind;

private import thepath: Path;

private import odood.lib.odoo.log: OdooLogRecord;
private import odood.lib.addons.repository: AddonRepository;
private import odood.utils.odoo.serie: OdooSerie;

private import colored;


/** Handle a release tag at HEAD, before a release command computes a new
  * version.
  *
  * Measured from a tag at HEAD a release finds no changes, so a release
  * whose push failed is pushed here: with `push`, when origin lacks the tag.
  * Otherwise there is nothing to release.
  *
  * Returns: null when HEAD has no release tag of `serie`, and the release
  * goes on; otherwise the exit code of the command.
  **/
Nullable!int finishReleaseAtHead(
        AddonRepository repo, in OdooSerie serie, in bool push,
        in bool dry_run, in bool fail_nothing_to_release) {
    auto head_tag = repo.releasedAtHead(serie);
    if (head_tag.isNull)
        return Nullable!int.init;

    immutable tag = head_tag.get.toString;
    if (push && !repo.listRemoteTags("origin").canFind(tag)) {
        if (dry_run) {
            infof("Would push release %s, tagged at HEAD, to origin.", tag);
            return 0.nullable;
        }
        infof("HEAD is released as %s, but origin lacks the tag: pushing it.", tag);
        repo.push(with_tag: tag);
        infof("Pushed branch and tag to origin.");
        return 0.nullable;
    }

    infof("Nothing to release: HEAD is already released as %s.", tag);
    return (fail_nothing_to_release ? 1 : 0).nullable;
}


/** Format a filesystem path for display relative to the project root.
  *
  * Falls back to the absolute path when `path` is outside the project root
  *
  * Params:
  *     project_root = Root directory of the Odood project.
  *     path         = Path to format.
  *     absolute     = When true, always return the absolute path.
  **/
string displayPath(in Path project_root, in Path path, in bool absolute = false) {
    if (absolute)
        return path.toAbsolute.toString;

    // Resolve symlinks on both sides so containment is decided on the canonical
    // locations (the project root or the addon dir may be reached via a
    // symlinked parent). A path that does not resolve, such as a dangling
    // symlink, is still printable, thus the fallback.
    auto root = project_root.exists(followSymlink: true) ?
        project_root.realPath : project_root.toAbsolute;
    auto abs = path.exists(followSymlink: true) ?
        path.realPath : path.toAbsolute;

    if (abs == root)
        return ".";
    if (abs.isInside(root))
        return abs.relativeTo(root).toString;
    return abs.toString;
}


/** Print a JSONValue to stdout as pretty-printed JSON.
  *
  * Central helper for every `--json` command so their output stays consistent.
  * Forward slashes are not escaped (the `\/` legacy default is noisy to read
  * and grep). Accepts an rvalue (`toJSON` needs a `const ref`, which the named
  * parameter provides).
  **/
void printJSON(in JSONValue value) {
    writeln(value.toJSON(true, JSONOptions.doNotEscapeSlashes));
}


/** Color log level, depending on log level itself
  *
  * Params:
  *     rec = OdooLogRecord, that represents single log statement
  * Returns:
  *     string that contains colored log level
  **/
auto colorLogLevel(in OdooLogRecord rec) {
    switch (rec.log_level) {
        case "DEBUG":
            return rec.log_level.bold.lightGray;
        case "INFO":
            return rec.log_level.bold.green;
        case "WARNING":
            return rec.log_level.bold.yellow;
        case "ERROR":
            return rec.log_level.bold.red;
        case "CRITICAL":
            return rec.log_level.bold.red;
        default:
            return rec.log_level.bold;
    }
}


/** Print single log record to stdout, applying colors
  **/
void printLogRecord(in OdooLogRecord rec) {
    writefln(
        "%s %s %s %s %s: %s",
        rec.date.lightBlue,
        rec.process_id.to!string.lightGray,
        rec.colorLogLevel,
        rec.db.cyan,
        rec.logger.magenta,
        rec.msg);
}


/** Print single log record to stdout in simplified form, applying colors
  **/
void printLogRecordSimplified(in OdooLogRecord rec) {
    import std.regex;

    immutable auto RE_LOG_RECORD_START = ctRegex!(
        r"(?P<date>\d{4}-\d{2}-\d{2}\s\d{2}:\d{2}:\d{2}\,\d{3})\s" ~
        r"(?P<processid>\d+)\s" ~
        r"(?P<loglevel>\S+)\s" ~
        r"(?P<db>\S+)\s" ~
        r"(?P<logger>\S+):\s(?=\`)");

    auto msg = rec.msg.replaceAll(
        RE_LOG_RECORD_START, "${loglevel} ${logger}: ");

    writefln(
        "%s %s: %s",
        rec.colorLogLevel,
        rec.logger.magenta,
        msg);
}


