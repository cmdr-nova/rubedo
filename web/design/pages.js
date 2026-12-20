import start from './p-start.js';
import foundations from './p-foundations.js';
import partsA from './p-parts-a.js';
import partsB from './p-parts-b.js';
import partsC from './p-parts-c.js';
import partsD from './p-parts-d.js';
import conversation from './p-conversation.js';
import flows from './p-flows.js';

export const groups = [
  { id: 'start', title: 'start', icon: 'house' },
  { id: 'foundations', title: 'foundations', icon: 'layers' },
  { id: 'actions', title: 'actions', icon: 'mouse-pointer-click' },
  { id: 'inputs', title: 'inputs', icon: 'text-cursor-input' },
  { id: 'overlays', title: 'overlays', icon: 'panels-top-left' },
  { id: 'navigation', title: 'navigation', icon: 'compass' },
  { id: 'content', title: 'content', icon: 'layout-panel-top' },
  { id: 'status', title: 'status', icon: 'loader' },
  { id: 'stats', title: 'stats & stories', icon: 'bar-chart' },
  { id: 'conversation', title: 'conversation', icon: 'message-circle' },
  { id: 'flows', title: 'flows', icon: 'workflow' },
];
export const pages = [
  ...start,
  ...foundations,
  ...partsA,
  ...partsB,
  ...partsC,
  ...partsD,
  ...conversation,
  ...flows,
];
