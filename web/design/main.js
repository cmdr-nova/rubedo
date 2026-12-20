// The guide's entry. The fixture daemon goes first, so no part the guide
// imports reaches for a real one; then the client's styles, then the guide's.
import './fixtures/daemon.ts';
import './fixtures/client.ts';
import '../src/app.css';
import './static.css';
import './docs.css';
import './shell.js';
