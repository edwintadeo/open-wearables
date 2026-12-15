<script lang="ts">
	import '../app.css';
	import { setLucideProps } from '@lucide/svelte';
	import { BRAND_NAME } from '$lib/config/brand';

	// The design's icons are 1px on screen at every size.
	setLucideProps({ strokeWidth: 1, absoluteStrokeWidth: true });

	let { children } = $props();
</script>

<svelte:head>
	<title>{BRAND_NAME}</title>
</svelte:head>

{@render children()}
