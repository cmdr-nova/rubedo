import { defineCollection } from 'astro:content';
import { docsLoader } from './docs/loader.mjs';

export const collections = { docs: defineCollection({ loader: docsLoader() }) };
