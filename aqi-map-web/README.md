# Bangkok Air Monitor web

The React and Leaflet frontend reads `/api/aqi`. Run the full stack from the [repository root](../README.md) or use Node 24 and `npm ci && npm run dev` against a running dashboard API. The development proxy defaults to `http://127.0.0.1:8088`. Set `VITE_DASHBOARD_API_TARGET` in the process environment to test another address.

Run `npm run lint` and `npm run build` to verify the frontend. The runtime image serves the compiled assets with nginx.
