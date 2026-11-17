// REST endpoints for the content role table (dual-mode component).
//   /content/hdb   - query historical content (date partition, time window, optional sym)
//   /content/meta  - return meta (schema) for the content table
//
// Same style as energy-analytics.q: each handler builds a parse-tree query and delegates to
// the GW through .restgw.query. The content table exists only when the dual-mode component is
// attached (it registers the `content role in .catalog.roles from its early catalog
// extension), and it is placed on hdb only, so there is no /content/rdb or /content/idb. With
// no `content role this file registers nothing and says so once.

if[not `content in key .catalog.roles;
    .log.info["content-analytics.q: no `content role in .catalog.roles (dual-mode not attached) - no /content/* routes registered"]];

if[`content in key .catalog.roles;
    .content.table:.catalog.roles`content;

    // ── HDB query ───────────────────────────────────────────────────────────
    // kx.rest hands a malformed `d` literal over as a null date; .restgw.requireDate turns that
    // into a 400 instead of a 200 [] (core/utils/rest.q). The t1/t2 timespans are guarded the
    // same way (.restgw.require): `?t1=garbage` is a 400, not a 200 with rows.
    contentHdbQuery:{[d;t1;t2;s]
        w:((=;`date;.restgw.requireDate d);(within;`time;(.restgw.require[`t1;-16h;t1];.restgw.require[`t2;-16h;t2])));
        if[not null s; w:w,enlist (=;`sym;enlist s)];
        .restgw.query[`hdb; (?;.content.table;w;0b;())]
     };

    contentHdbREST:{contentHdbQuery . value x[`arg]};

    // ── Meta ────────────────────────────────────────────────────────────────
    // Meta delegated to HDB (authoritative schema including date column).
    contentMetaREST:{[x] .restgw.query[`hdb; "0!meta `",string .content.table]};

    // ── Endpoint registrations ──────────────────────────────────────────────
    .endpoints.contentHdb:(!). flip (
        (`request; `get);
        (`endpoint; "/content/hdb");
        (`description; "Query the content table on an HDB (historical)");
        (`qFunc; contentHdbREST);
        (
            `params;
            .rest.reg.data[`d;-14h;1b;.z.D-1;"Partition date to query"],
            .rest.reg.data[`t1;-16h;0b;0D00:00:00.000000000;"Lower time bound (timespan)"],
            .rest.reg.data[`t2;-16h;0b;0D23:59:59.999999999;"Upper time bound (timespan)"],
            .rest.reg.data[`s;-11h;0b;`;"Source sym (the loader's -s tag, e.g. dukes) to filter for"]
        )
     );

    .endpoints.contentMeta:(!). flip (
        (`request; `get);
        (`endpoint; "/content/meta");
        (`description; "Return meta (schema) for the content table");
        (`qFunc; contentMetaREST);
        (`params; ())
     );
 ];
