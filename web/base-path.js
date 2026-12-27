// Internet-mode links look like /t/<token>[/display/<id>]. Keeping the token in the address
// means that bookmarks and home-screen icons, which may not share cookies, still open.
export const basePath = globalThis.location?.pathname?.match(/^\/t\/[^/]+(?=\/|$)/)?.[0] || '';
export const displayPath = (id) => `${basePath}/display/${encodeURIComponent(id)}`;
