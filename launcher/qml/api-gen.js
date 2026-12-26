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
