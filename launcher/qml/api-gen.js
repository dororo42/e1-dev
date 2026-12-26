.pragma library
// Request-generation gate for the launcher's GET/POST pairs.
// A POST invalidates every GET started before it (and any GET started while
// the POST was in flight), so a late status reply can never overwrite the
// state produced by a newer user command.
var seq = {};
var posting = {};

function startPost(name) {
    posting[name] = true;
    seq[name] = (seq[name] || 0) + 1;
    var done = false;
    return {
        finish: function () {
            if (done) return false;
            done = true;
            posting[name] = false;
            seq[name] = (seq[name] || 0) + 1;
            return true;
        }
    };
}

function getToken(name) {
    return { seq: seq[name] || 0, posting: !!posting[name] };
}

function getFresh(name, token) {
    return !posting[name] && (seq[name] || 0) === token.seq;
}

// Reject null, arrays and primitives before any Apply touches response fields.
function isPlainObject(v) {
    return typeof v === "object" && v !== null && !Array.isArray(v);
}

// Strict-enough schema for the launcher's status/control replies: api.sh always
// emits booleans for ok/running, numeric gain/activity/port, and string errors.
function stateSchema(j) {
    if (!isPlainObject(j)) return false;
    if (j.ok !== undefined && typeof j.ok !== "boolean") return false;
    if (j.running !== undefined && typeof j.running !== "boolean") return false;
    if (j.readwrite !== undefined && typeof j.readwrite !== "boolean" &&
        j.readwrite !== 0 && j.readwrite !== 1) return false;
    if (j.gain !== undefined && (typeof j.gain !== "number" || !isFinite(j.gain))) return false;
    if (j.activity !== undefined && (typeof j.activity !== "number" || !isFinite(j.activity))) return false;
    if (j.uptime !== undefined && (typeof j.uptime !== "number" || !isFinite(j.uptime))) return false;
    if (j.error !== undefined && typeof j.error !== "string") return false;
    if (j.detail !== undefined && typeof j.detail !== "string") return false;
    return true;
}
