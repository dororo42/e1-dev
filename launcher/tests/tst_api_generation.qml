import QtQuick 2.9
import QtTest 1.1
import "qml/api-gen.js" as ApiGen

Item {
    width: 320; height: 320
    TestCase {
        name: "ApiGeneration"
        when: windowShown

        function test_get_invalidated_by_post() {
            var t1 = ApiGen.getToken("ftp");
            verify(ApiGen.getFresh("ftp", t1));

            var g = ApiGen.startPost("ftp");
            verify(!ApiGen.getFresh("ftp", t1));      // POST in flight
            var t2 = ApiGen.getToken("ftp");          // GET started while POST in flight
            verify(!ApiGen.getFresh("ftp", t2));
            verify(g.finish());                       // POST completes
            verify(!ApiGen.getFresh("ftp", t2));      // GET from during POST stays stale
            verify(!g.finish());                      // double finish is inert

            var t3 = ApiGen.getToken("ftp");
            verify(ApiGen.getFresh("ftp", t3));
        }

        function test_state_schema_rejects_null_array_and_wrong_types() {
            verify(!ApiGen.isPlainObject(null))
            verify(!ApiGen.isPlainObject([]))
            verify(!ApiGen.isPlainObject("ok"))
            verify(!ApiGen.isPlainObject(42))
            verify(ApiGen.isPlainObject({}))
            verify(ApiGen.stateSchema({ok: true, running: false, gain: 80, activity: 123}))
            verify(ApiGen.stateSchema({ok: true, running: true, readwrite: 0}))
            verify(ApiGen.stateSchema({ok: true, activity: 123, uptime: 456}))
            verify(!ApiGen.stateSchema({uptime: "456"}))
            verify(!ApiGen.stateSchema(null))
            verify(!ApiGen.stateSchema([]))
            verify(!ApiGen.stateSchema({running: "false"}))
            verify(!ApiGen.stateSchema({ok: 1}))
            verify(!ApiGen.stateSchema({gain: "80"}))
            verify(!ApiGen.stateSchema({error: 12}))
        }

        function test_services_are_independent() {
            var a = ApiGen.getToken("vmpc");
            var b = ApiGen.getToken("webdav");
            var g = ApiGen.startPost("vmpc");
            verify(!ApiGen.getFresh("vmpc", a));
            verify(ApiGen.getFresh("webdav", b));
            verify(g.finish());
            var c = ApiGen.getToken("vmpc");
            verify(ApiGen.getFresh("vmpc", c));
            verify(ApiGen.getFresh("webdav", b));
        }
    }
}
