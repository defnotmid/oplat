#+build linux, windows
// The Vulkan 1.3 backend, after the Vulkan 1.3 specification
// (https://registry.khronos.org/vulkan/specs/1.3-extensions/html/vkspec.html).
// The loader is opened at run time (core:dynlib), so a machine without it
// gets .No_Library, not a failed start.
//
// - Every image stays in VK_IMAGE_LAYOUT_GENERAL after one transition at
//   creation, so a barrier is one global memory barrier (VkMemoryBarrier2),
//   never a per-image layout change.
// - Clip space is +Y up (GPU_LAYOUT.md): each pass's viewport has a negative
//   height (VK_KHR_maintenance1, core since 1.1).
// - The timeline is one timeline semaphore (core since 1.2).
// - vendor:vulkan's procedures are globals, so a process has one device.
package gpu

import "base:intrinsics"
import "base:runtime"
import "core:dynlib"
import "core:fmt"
import vk "vendor:vulkan"

when ODIN_OS == .Windows {
	LOADER :: "vulkan-1.dll"
} else {
	LOADER :: "libvulkan.so.1"
}

VALIDATION_LAYER :: "VK_LAYER_KHRONOS_validation"
when ODIN_OS == .Windows {
	PLATFORM_SURFACE :: "VK_KHR_win32_surface"
} else {
	PLATFORM_SURFACE :: "VK_KHR_wayland_surface"
}
MAX_SWAPCHAIN_IMAGES :: 16

// A setup command buffer and the point of the submit it last went in.
Setup_Cmd :: struct {
	cmd:   vk.CommandBuffer,
	point: u64,
}

Device_Backend :: struct {
	lib:          dynlib.Library,
	instance:     vk.Instance,
	messenger:    vk.DebugUtilsMessengerEXT,
	physical:     vk.PhysicalDevice,
	vk_device:    vk.Device,
	queue:        vk.Queue,
	family:       u32,
	semaphore:    vk.Semaphore,
	layout:       vk.PipelineLayout,
	// The shaders' tables (GPU_LAYOUT.md): set 0, its textures at binding 0,
	// its storage images at binding 1 and its samplers at binding 2.
	set_layout:   vk.DescriptorSetLayout,
	set_pool:     vk.DescriptorPool,
	set:          vk.DescriptorSet,
	samplers:     [MAX_SAMPLERS]vk.Sampler,
	setup_pool:   vk.CommandPool,
	// A new texture's first layout transition waits in `pending`, by slot,
	// and rides the next submit: one barrier for all of them, in a setup
	// command buffer ahead of the recorder's in the same batch. A setup
	// command buffer is reused once its submit is done, and another is made
	// when none is, so neither texture_create nor submit waits for the queue.
	setup_cmds:   [dynamic]Setup_Cmd,
	pending:      [dynamic]u16,
	setup_barriers: [dynamic]vk.ImageMemoryBarrier2, // setup_begin's scratch
	memory:       vk.PhysicalDeviceMemoryProperties,
	// The memory types every texture oplat admits takes, for heaps
	// (device_init); 0: none in common.
	texture_types: u32,
	// The workgroup limits a compute pipeline's group_size is checked against.
	max_group:    [3]u32,
	max_group_invocations: u32,
	// What the loader and the device offer for presenting.
	has_platform: bool, // VK_KHR_surface and the OS's surface extension
	has_headless: bool, // VK_KHR_surface and VK_EXT_headless_surface
	has_swapchain: bool, // VK_KHR_swapchain
	name_storage: [vk.MAX_PHYSICAL_DEVICE_NAME_SIZE]u8,
}

Texture_Backend :: struct {
	image:     vk.Image,
	view:      vk.ImageView, // every level and layer, for sampling (and as a 2D target)
	// A view per level and layer (level * layers + layer), to render into,
	// for a colour target with several levels or array layers.
	target_views: []vk.ImageView,
	vk_format: vk.Format,
	ready:     u64, // the point of the submit its first layout transition rode; 0 while pending
	aspect:    vk.ImageAspectFlags, // DEPTH for a depth format, COLOR otherwise
}

Block_Backend :: struct {
	buffer: vk.Buffer, // over all of it, for slabs; none in a block of textures
	memory: vk.DeviceMemory,
}

Pipeline_Backend :: struct {
	pipeline: vk.Pipeline,
}

Compute_Backend :: struct {
	pipeline: vk.Pipeline,
}

Recorder_Backend :: struct {
	pool:    vk.CommandPool,
	cmd:     vk.CommandBuffer,
	// Two timestamps per timed pass, made with the first one.
	queries: vk.QueryPool,
	// Placed textures texture_init named since the last barrier, by slot,
	// whose layout changes the next barrier records with its own stages.
	inits:   [dynamic]u16,
	init_barriers: [dynamic]vk.ImageMemoryBarrier2, // its scratch
}

// Each is a mandatory sampled, filtered, colour-attachment and blended
// format in Vulkan 1.3, but R32_SFLOAT, which is sampled and rendered only
// (and D32_SFLOAT, a mandatory depth one).
VK_FORMAT := [Format]vk.Format {
	.Invalid      = .UNDEFINED,
	.RGBA8_Unorm  = .R8G8B8A8_UNORM,
	.BGRA8_Unorm  = .B8G8R8A8_UNORM,
	.R8_Unorm     = .R8_UNORM,
	.R16_Float    = .R16_SFLOAT,
	.RG16_Float   = .R16G16_SFLOAT,
	.RGBA16_Float = .R16G16B16A16_SFLOAT,
	.R16_Unorm    = .R16_UNORM,
	.R32_Float    = .R32_SFLOAT,
	.D32_Float    = .D32_SFLOAT,
	.BC1_Unorm    = .BC1_RGBA_UNORM_BLOCK,
	.BC4_Unorm    = .BC4_UNORM_BLOCK,
	.BC5_Unorm    = .BC5_UNORM_BLOCK,
	.BC6H_UFloat  = .BC6H_UFLOAT_BLOCK,
	.BC7_Unorm    = .BC7_UNORM_BLOCK,
}

VK_BLEND := [Blend_Factor]vk.BlendFactor {
	.Zero                = .ZERO,
	.One                 = .ONE,
	.Src_Color           = .SRC_COLOR,
	.One_Minus_Src_Color = .ONE_MINUS_SRC_COLOR,
	.Dst_Color           = .DST_COLOR,
	.One_Minus_Dst_Color = .ONE_MINUS_DST_COLOR,
	.Src_Alpha           = .SRC_ALPHA,
	.One_Minus_Src_Alpha = .ONE_MINUS_SRC_ALPHA,
	.Dst_Alpha           = .DST_ALPHA,
	.One_Minus_Dst_Alpha = .ONE_MINUS_DST_ALPHA,
	.Src_Alpha_Saturate  = .SRC_ALPHA_SATURATE,
}

VK_COMPARE := [Compare]vk.CompareOp {
	.Always        = .ALWAYS,
	.Greater       = .GREATER,
	.Greater_Equal = .GREATER_OR_EQUAL,
}

VK_LOAD := [Load]vk.AttachmentLoadOp {
	.Load      = .LOAD,
	.Clear     = .CLEAR,
	.Dont_Care = .DONT_CARE,
}

VK_STORE := [Store]vk.AttachmentStoreOp {
	.Store     = .STORE,
	.Dont_Care = .DONT_CARE,
}

// 1 or 4: what texture_create and pipeline_create allow.
@(private = "file")
sample_flags :: proc(n: u32) -> vk.SampleCountFlags {
	return {._4} if n == 4 else {._1}
}

VK_INDEX := [Index_Type]vk.IndexType {
	.U16 = .UINT16,
	.U32 = .UINT32,
}

// A surface and its swapchain. Images stay in GENERAL like every other
// image: acquire moves the next one from UNDEFINED (its contents discarded)
// and submit moves it to PRESENT_SRC, the only other layouts gpu uses.
Surface_Backend :: struct {
	vk_surface:    vk.SurfaceKHR,
	swapchain:     vk.SwapchainKHR,
	vk_format:     vk.Format,
	color_space:   vk.ColorSpaceKHR,
	mode:          vk.PresentModeKHR,
	images:        [MAX_SWAPCHAIN_IMAGES]vk.Image,
	views:         [MAX_SWAPCHAIN_IMAGES]vk.ImageView,
	// Per image: the semaphore its acquire signalled, and the one its submit
	// signals for present to wait on. `spare` is the next acquire's; after
	// it, the spare and the image's acquire semaphore swap.
	image_acquire: [MAX_SWAPCHAIN_IMAGES]vk.Semaphore,
	image_present: [MAX_SWAPCHAIN_IMAGES]vk.Semaphore,
	spare:         vk.Semaphore,
	image_count:   u32,
	width, height: u32, // the images'
	asked:         [2]u32, // the size acquire last asked for
	stale:         bool, // out of date or suboptimal: made again on the next acquire
	// The point of the submit that waited on each acquire semaphore (and on
	// the spare): a semaphore is reused only once that wait is done.
	acquire_point: [MAX_SWAPCHAIN_IMAGES]u64,
	spare_point:   u64,
	// The frame number the swapchain was made at: present ids are its own,
	// so earlier frames, presented to the one before, count as shown.
	base_frame:    u64,
}

@(private = "file")
debug_callback :: proc "system" (severity: vk.DebugUtilsMessageSeverityFlagsEXT, types: vk.DebugUtilsMessageTypeFlagsEXT, data: ^vk.DebugUtilsMessengerCallbackDataEXT, user: rawptr) -> b32 {
	context = runtime.default_context()
	if .ERROR in severity {
		// Any thread's call can report one (pipelines are made outside the lock).
		intrinsics.atomic_add(&(^Device)(user).validation_errors, 1)
		fmt.eprintln("gpu (Vulkan validation):", data.pMessage)
	} else if .WARNING in severity {
		fmt.eprintln("gpu (Vulkan validation, warning):", data.pMessage)
	}
	return false
}

@(private = "file")
check :: proc(r: vk.Result) -> Error {
	#partial switch r {
	case .SUCCESS:
		return .None
	case .ERROR_OUT_OF_HOST_MEMORY, .ERROR_OUT_OF_DEVICE_MEMORY:
		return .Out_Of_Memory
	case .ERROR_DEVICE_LOST:
		return .Device_Lost
	}
	return .No_Device
}

@(private = "file")
has_instance_extension :: proc(name: string) -> bool {
	n: u32
	vk.EnumerateInstanceExtensionProperties(nil, &n, nil)
	props := make([]vk.ExtensionProperties, n, context.temp_allocator)
	vk.EnumerateInstanceExtensionProperties(nil, &n, raw_data(props))
	for &p in props do if string(cstring(&p.extensionName[0])) == name do return true
	return false
}

@(private = "file")
has_device_extension :: proc(physical: vk.PhysicalDevice, name: string) -> bool {
	n: u32
	vk.EnumerateDeviceExtensionProperties(physical, nil, &n, nil)
	props := make([]vk.ExtensionProperties, n, context.temp_allocator)
	vk.EnumerateDeviceExtensionProperties(physical, nil, &n, raw_data(props))
	for &p in props do if string(cstring(&p.extensionName[0])) == name do return true
	return false
}

@(private = "file")
has_layer :: proc(name: string) -> bool {
	n: u32
	vk.EnumerateInstanceLayerProperties(&n, nil)
	layers := make([]vk.LayerProperties, n, context.temp_allocator)
	vk.EnumerateInstanceLayerProperties(&n, raw_data(layers))
	for &l in layers do if string(cstring(&l.layerName[0])) == name do return true
	return false
}

// The features GPU_LAYOUT.md requires, enabled at device creation; the first
// one missing is named in Device.missing.
@(private = "file")
Features :: struct {
	base: vk.PhysicalDeviceFeatures2,
	v12:  vk.PhysicalDeviceVulkan12Features,
	v13:  vk.PhysicalDeviceVulkan13Features,
}

@(private = "file")
features_query :: proc(physical: vk.PhysicalDevice, f: ^Features) {
	f.v13 = {sType = .PHYSICAL_DEVICE_VULKAN_1_3_FEATURES}
	f.v12 = {sType = .PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, pNext = &f.v13}
	f.base = {sType = .PHYSICAL_DEVICE_FEATURES_2, pNext = &f.v12}
	vk.GetPhysicalDeviceFeatures2(physical, &f.base)
}

@(private = "file")
features_missing :: proc(f: ^Features) -> string {
	switch {
	case !f.base.features.independentBlend:
		return "independentBlend"
	case !f.v13.dynamicRendering:
		return "dynamicRendering"
	case !f.v13.synchronization2:
		return "synchronization2"
	case !f.v12.timelineSemaphore:
		return "timelineSemaphore"
	case !f.v12.bufferDeviceAddress:
		return "bufferDeviceAddress"
	case !f.v12.scalarBlockLayout:
		return "scalarBlockLayout"
	case !f.v13.shaderTerminateInvocation:
		return "shaderTerminateInvocation"
	case !f.v12.runtimeDescriptorArray:
		return "runtimeDescriptorArray"
	case !f.v12.descriptorBindingPartiallyBound:
		return "descriptorBindingPartiallyBound"
	case !f.v12.descriptorBindingSampledImageUpdateAfterBind:
		return "descriptorBindingSampledImageUpdateAfterBind"
	case !f.v12.descriptorBindingStorageImageUpdateAfterBind:
		return "descriptorBindingStorageImageUpdateAfterBind"
	case !f.v12.descriptorBindingUpdateUnusedWhilePending:
		return "descriptorBindingUpdateUnusedWhilePending"
	case !f.v12.shaderSampledImageArrayNonUniformIndexing:
		return "shaderSampledImageArrayNonUniformIndexing"
	case !f.v12.shaderStorageImageArrayNonUniformIndexing:
		return "shaderStorageImageArrayNonUniformIndexing"
	}
	return ""
}

@(private = "file")
features_enable :: proc(f: ^Features) {
	// Colour targets blend on their own (ovg's motion twin).
	f.base = {sType = .PHYSICAL_DEVICE_FEATURES_2, pNext = &f.v12, features = {independentBlend = true}}
	f.v13 = {
		sType                          = .PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
		dynamicRendering               = true,
		synchronization2               = true,
		shaderTerminateInvocation      = true,
	}
	f.v12 = {
		sType                                        = .PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
		pNext                                        = &f.v13,
		timelineSemaphore                            = true,
		bufferDeviceAddress                          = true,
		scalarBlockLayout                            = true,
		runtimeDescriptorArray                       = true,
		descriptorBindingPartiallyBound              = true,
		descriptorBindingSampledImageUpdateAfterBind = true,
		descriptorBindingStorageImageUpdateAfterBind = true,
		descriptorBindingUpdateUnusedWhilePending    = true,
		// A handle read at a run-time index, NonUniform (GPU_LAYOUT.md).
		shaderSampledImageArrayNonUniformIndexing    = true,
		shaderStorageImageArrayNonUniformIndexing    = true,
	}
}

// Picks the first device with Vulkan 1.3, a graphics and compute queue and
// every feature, preferring a discrete GPU, then an integrated one, then
// anything else (lavapipe).
@(private = "file")
pick_device :: proc(d: ^Device) -> Error {
	n: u32
	vk.EnumeratePhysicalDevices(d.instance, &n, nil)
	if n == 0 do return .No_Device
	physicals := make([]vk.PhysicalDevice, n, context.temp_allocator)
	vk.EnumeratePhysicalDevices(d.instance, &n, raw_data(physicals))
	best, best_rank := -1, max(int)
	missing := ""
	for p, i in physicals {
		props: vk.PhysicalDeviceProperties
		vk.GetPhysicalDeviceProperties(p, &props)
		if props.apiVersion < vk.API_VERSION_1_3 do continue
		f: Features
		features_query(p, &f)
		if m := features_missing(&f); m != "" {
			missing = m
			continue
		}
		if _, _, ok := queue_family(p); !ok do continue
		rank: int
		#partial switch props.deviceType {
		case .DISCRETE_GPU:
			rank = 0
		case .INTEGRATED_GPU:
			rank = 1
		case:
			rank = 2
		}
		if rank < best_rank do best, best_rank = i, rank
	}
	if best < 0 {
		d.missing = missing
		return .Missing_Feature if missing != "" else .No_Device
	}
	d.physical = physicals[best]
	family: vk.QueueFamilyProperties
	d.family, family, _ = queue_family(d.physical)
	props: vk.PhysicalDeviceProperties
	vk.GetPhysicalDeviceProperties(d.physical, &props)
	copy(d.name_storage[:], props.deviceName[:])
	d.name = string(cstring(&d.name_storage[0]))
	d.software = props.deviceType == .CPU
	d.max_group = props.limits.maxComputeWorkGroupSize
	d.max_group_invocations = props.limits.maxComputeWorkGroupInvocations
	// Timestamps where the queue keeps them.
	if family.timestampValidBits > 0 do d.tick_ns = f64(props.limits.timestampPeriod)
	vk.GetPhysicalDeviceMemoryProperties(d.physical, &d.memory)
	return .None
}

@(private = "file")
queue_family :: proc(p: vk.PhysicalDevice) -> (u32, vk.QueueFamilyProperties, bool) {
	n: u32
	vk.GetPhysicalDeviceQueueFamilyProperties(p, &n, nil)
	families := make([]vk.QueueFamilyProperties, n, context.temp_allocator)
	vk.GetPhysicalDeviceQueueFamilyProperties(p, &n, raw_data(families))
	want := vk.QueueFlags{.GRAPHICS, .COMPUTE}
	for f, i in families do if want <= f.queueFlags do return u32(i), f, true
	return 0, {}, false
}

_device_init :: proc(d: ^Device, desc: Device_Desc) -> Error {
	lib, ok := dynlib.load_library(desc.vulkan_library if desc.vulkan_library != "" else LOADER)
	if !ok do return .No_Library
	d.lib = lib
	get_proc, found := dynlib.symbol_address(lib, "vkGetInstanceProcAddr")
	if !found do return .No_Library
	vk.load_proc_addresses_global(get_proc)

	layers: [1]cstring
	extensions: [4]cstring
	layer_count, extension_count: u32
	if has_instance_extension(vk.KHR_SURFACE_EXTENSION_NAME) {
		extensions[extension_count] = vk.KHR_SURFACE_EXTENSION_NAME
		extension_count += 1
		if has_instance_extension(PLATFORM_SURFACE) {
			extensions[extension_count] = PLATFORM_SURFACE
			extension_count += 1
			d.has_platform = true
		}
		if has_instance_extension(vk.EXT_HEADLESS_SURFACE_EXTENSION_NAME) {
			extensions[extension_count] = vk.EXT_HEADLESS_SURFACE_EXTENSION_NAME
			extension_count += 1
			d.has_headless = true
		}
	}
	debug_utils := false
	if desc.debug && has_layer(VALIDATION_LAYER) {
		layers[0], layer_count = VALIDATION_LAYER, 1
		extensions[extension_count] = vk.EXT_DEBUG_UTILS_EXTENSION_NAME
		extension_count += 1
		debug_utils = true
	} else if desc.debug {
		fmt.eprintln("gpu: debug asked for, but", VALIDATION_LAYER, "isn't installed")
	}
	app := vk.ApplicationInfo {
		sType      = .APPLICATION_INFO,
		apiVersion = vk.API_VERSION_1_3,
	}
	ici := vk.InstanceCreateInfo {
		sType                   = .INSTANCE_CREATE_INFO,
		pApplicationInfo        = &app,
		enabledLayerCount       = layer_count,
		ppEnabledLayerNames     = raw_data(layers[:]),
		enabledExtensionCount   = extension_count,
		ppEnabledExtensionNames = raw_data(extensions[:]),
	}
	check(vk.CreateInstance(&ici, nil, &d.instance)) or_return
	vk.load_proc_addresses_instance(d.instance)
	if debug_utils {
		mci := vk.DebugUtilsMessengerCreateInfoEXT {
			sType           = .DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT,
			messageSeverity = {.WARNING, .ERROR},
			messageType     = {.GENERAL, .VALIDATION, .PERFORMANCE},
			pfnUserCallback = debug_callback,
			pUserData       = d,
		}
		check(vk.CreateDebugUtilsMessengerEXT(d.instance, &mci, nil, &d.messenger)) or_return
	}

	pick_device(d) or_return
	priority: f32 = 1
	qci := vk.DeviceQueueCreateInfo {
		sType            = .DEVICE_QUEUE_CREATE_INFO,
		queueFamilyIndex = d.family,
		queueCount       = 1,
		pQueuePriorities = &priority,
	}
	f: Features
	features_enable(&f)
	device_extensions: [3]cstring
	device_extension_count: u32
	// Present ids and waits are optional: without them surface_wait waits
	// for nothing.
	present_id := vk.PhysicalDevicePresentIdFeaturesKHR {
		sType = .PHYSICAL_DEVICE_PRESENT_ID_FEATURES_KHR,
	}
	present_wait := vk.PhysicalDevicePresentWaitFeaturesKHR {
		sType = .PHYSICAL_DEVICE_PRESENT_WAIT_FEATURES_KHR,
		pNext = &present_id,
	}
	if (d.has_platform || d.has_headless) && has_device_extension(d.physical, vk.KHR_SWAPCHAIN_EXTENSION_NAME) {
		device_extensions[0], device_extension_count = vk.KHR_SWAPCHAIN_EXTENSION_NAME, 1
		d.has_swapchain = true
		if has_device_extension(d.physical, vk.KHR_PRESENT_ID_EXTENSION_NAME) && has_device_extension(d.physical, vk.KHR_PRESENT_WAIT_EXTENSION_NAME) {
			q := vk.PhysicalDeviceFeatures2 {
				sType = .PHYSICAL_DEVICE_FEATURES_2,
				pNext = &present_wait,
			}
			vk.GetPhysicalDeviceFeatures2(d.physical, &q)
			if present_id.presentId && present_wait.presentWait {
				device_extensions[1], device_extensions[2], device_extension_count = vk.KHR_PRESENT_ID_EXTENSION_NAME, vk.KHR_PRESENT_WAIT_EXTENSION_NAME, 3
				f.v13.pNext = &present_wait
				d.present_wait = true
			}
		}
	}
	dci := vk.DeviceCreateInfo {
		sType                   = .DEVICE_CREATE_INFO,
		pNext                   = &f.base,
		queueCreateInfoCount    = 1,
		pQueueCreateInfos       = &qci,
		enabledExtensionCount   = device_extension_count,
		ppEnabledExtensionNames = raw_data(device_extensions[:]),
	}
	check(vk.CreateDevice(d.physical, &dci, nil, &d.vk_device)) or_return
	vk.load_proc_addresses_device(d.vk_device)
	vk.GetDeviceQueue(d.vk_device, d.family, 0, &d.queue)

	stci := vk.SemaphoreTypeCreateInfo {
		sType         = .SEMAPHORE_TYPE_CREATE_INFO,
		semaphoreType = .TIMELINE,
	}
	sci := vk.SemaphoreCreateInfo {
		sType = .SEMAPHORE_CREATE_INFO,
		pNext = &stci,
	}
	check(vk.CreateSemaphore(d.vk_device, &sci, nil, &d.semaphore)) or_return

	tables_layout(d) or_return
	push := vk.PushConstantRange {
		stageFlags = {.VERTEX, .FRAGMENT, .COMPUTE},
		size       = PUSH_SIZE,
	}
	plci := vk.PipelineLayoutCreateInfo {
		sType                  = .PIPELINE_LAYOUT_CREATE_INFO,
		setLayoutCount         = 1,
		pSetLayouts            = &d.set_layout,
		pushConstantRangeCount = 1,
		pPushConstantRanges    = &push,
	}
	check(vk.CreatePipelineLayout(d.vk_device, &plci, nil, &d.layout)) or_return

	pci := vk.CommandPoolCreateInfo {
		sType            = .COMMAND_POOL_CREATE_INFO,
		flags            = {.TRANSIENT, .RESET_COMMAND_BUFFER},
		queueFamilyIndex = d.family,
	}
	check(vk.CreateCommandPool(d.vk_device, &pci, nil, &d.setup_pool)) or_return
	d.setup_cmds = make([dynamic]Setup_Cmd, d.allocator)
	d.pending = make([dynamic]u16, d.allocator)
	d.setup_barriers = make([dynamic]vk.ImageMemoryBarrier2, d.allocator)
	// The memory types heaps can be in, worked out once here, so no call
	// races to do it.
	d.texture_types = texture_types(d)
	return tables_fill(d)
}

// Set 0's layout, pool and one set: a texture per slot at binding 0 and a
// storage image per slot at binding 1, written while sets that use them are
// in flight (update after bind, unused while pending), and the MAX_SAMPLERS
// samplers at binding 2, written once.
@(private = "file")
tables_layout :: proc(d: ^Device) -> Error {
	n := u32(len(d.textures))
	v12 := vk.PhysicalDeviceVulkan12Properties {
		sType = .PHYSICAL_DEVICE_VULKAN_1_2_PROPERTIES,
	}
	p2 := vk.PhysicalDeviceProperties2 {
		sType = .PHYSICAL_DEVICE_PROPERTIES_2,
		pNext = &v12,
	}
	vk.GetPhysicalDeviceProperties2(d.physical, &p2)
	if n > v12.maxPerStageDescriptorUpdateAfterBindSampledImages || n > v12.maxDescriptorSetUpdateAfterBindSampledImages {
		d.missing = "maxPerStageDescriptorUpdateAfterBindSampledImages (lower Device_Desc.max_textures)"
		return .Missing_Feature
	}
	if n > v12.maxPerStageDescriptorUpdateAfterBindStorageImages || n > v12.maxDescriptorSetUpdateAfterBindStorageImages {
		d.missing = "maxPerStageDescriptorUpdateAfterBindStorageImages (lower Device_Desc.max_textures)"
		return .Missing_Feature
	}
	// Every stage sees both image bindings, and a fragment stage its colour
	// targets too; samplers don't count against this limit.
	if 2 * n + MAX_COLOR_TARGETS > v12.maxPerStageUpdateAfterBindResources {
		d.missing = "maxPerStageUpdateAfterBindResources (lower Device_Desc.max_textures)"
		return .Missing_Feature
	}
	bindings := [3]vk.DescriptorSetLayoutBinding {
		{binding = 0, descriptorType = .SAMPLED_IMAGE, descriptorCount = n, stageFlags = {.VERTEX, .FRAGMENT, .COMPUTE}},
		{binding = 1, descriptorType = .STORAGE_IMAGE, descriptorCount = n, stageFlags = {.VERTEX, .FRAGMENT, .COMPUTE}},
		{binding = 2, descriptorType = .SAMPLER, descriptorCount = MAX_SAMPLERS, stageFlags = {.VERTEX, .FRAGMENT, .COMPUTE}},
	}
	table :: vk.DescriptorBindingFlags{.PARTIALLY_BOUND, .UPDATE_AFTER_BIND, .UPDATE_UNUSED_WHILE_PENDING}
	flags := [3]vk.DescriptorBindingFlags{table, table, {}}
	bfci := vk.DescriptorSetLayoutBindingFlagsCreateInfo {
		sType         = .DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO,
		bindingCount  = len(flags),
		pBindingFlags = &flags[0],
	}
	dslci := vk.DescriptorSetLayoutCreateInfo {
		sType        = .DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
		pNext        = &bfci,
		flags        = {.UPDATE_AFTER_BIND_POOL},
		bindingCount = len(bindings),
		pBindings    = &bindings[0],
	}
	check(vk.CreateDescriptorSetLayout(d.vk_device, &dslci, nil, &d.set_layout)) or_return
	sizes := [3]vk.DescriptorPoolSize {
		{type = .SAMPLED_IMAGE, descriptorCount = n},
		{type = .STORAGE_IMAGE, descriptorCount = n},
		{type = .SAMPLER, descriptorCount = MAX_SAMPLERS},
	}
	dpci := vk.DescriptorPoolCreateInfo {
		sType         = .DESCRIPTOR_POOL_CREATE_INFO,
		flags         = {.UPDATE_AFTER_BIND},
		maxSets       = 1,
		poolSizeCount = len(sizes),
		pPoolSizes    = &sizes[0],
	}
	check(vk.CreateDescriptorPool(d.vk_device, &dpci, nil, &d.set_pool)) or_return
	dsai := vk.DescriptorSetAllocateInfo {
		sType              = .DESCRIPTOR_SET_ALLOCATE_INFO,
		descriptorPool     = d.set_pool,
		descriptorSetCount = 1,
		pSetLayouts        = &d.set_layout,
	}
	return check(vk.AllocateDescriptorSets(d.vk_device, &dsai, &d.set))
}

// Slot 0's texture of zeros in every texture entry, and the samplers. The
// storage entries start empty: slot 0 has no storage view (GPU_LAYOUT.md).
@(private = "file")
tables_fill :: proc(d: ^Device) -> Error {
	zero := &d.textures[0]
	zero^ = {width = 1, height = 1, format = .RGBA8_Unorm, usage = {.Sampled}, levels = 1}
	_texture_create(d, zero, {width = 1, height = 1, format = .RGBA8_Unorm, usage = {.Sampled}, levels = 1}) or_return
	// Its transition, then its zeros, in the device's first submit.
	d.timeline += 1
	cmd := setup_begin(d, d.timeline) or_return
	value: vk.ClearColorValue
	range := vk.ImageSubresourceRange {
		aspectMask = {.COLOR},
		levelCount = 1,
		layerCount = 1,
	}
	vk.CmdClearColorImage(cmd, zero.image, .GENERAL, &value, 1, &range)
	mb := vk.MemoryBarrier2 {
		sType         = .MEMORY_BARRIER_2,
		srcStageMask  = {.CLEAR},
		srcAccessMask = {.TRANSFER_WRITE},
		dstStageMask  = {.ALL_COMMANDS},
		dstAccessMask = {.MEMORY_READ},
	}
	di := vk.DependencyInfo {
		sType              = .DEPENDENCY_INFO,
		memoryBarrierCount = 1,
		pMemoryBarriers    = &mb,
	}
	vk.CmdPipelineBarrier2(cmd, &di)
	vk.EndCommandBuffer(cmd)
	cbi := vk.CommandBufferSubmitInfo {
		sType         = .COMMAND_BUFFER_SUBMIT_INFO,
		commandBuffer = cmd,
	}
	ssi := vk.SemaphoreSubmitInfo {
		sType     = .SEMAPHORE_SUBMIT_INFO,
		semaphore = d.semaphore,
		value     = d.timeline,
		stageMask = {.ALL_COMMANDS},
	}
	si := vk.SubmitInfo2 {
		sType                    = .SUBMIT_INFO_2,
		commandBufferInfoCount   = 1,
		pCommandBufferInfos      = &cbi,
		signalSemaphoreInfoCount = 1,
		pSignalSemaphoreInfos    = &ssi,
	}
	check(vk.QueueSubmit2(d.queue, 1, &si, 0)) or_return
	images := make([]vk.DescriptorImageInfo, len(d.textures), context.temp_allocator)
	for &info in images do info = {imageView = zero.view, imageLayout = .GENERAL}
	samplers: [MAX_SAMPLERS]vk.DescriptorImageInfo
	for &smp, i in d.samplers {
		desc := sampler_desc(i)
		filter := vk.Filter.LINEAR if desc.filter == .Linear else vk.Filter.NEAREST
		address := [Address]vk.SamplerAddressMode {
			.Clamp  = .CLAMP_TO_EDGE,
			.Repeat = .REPEAT,
		}
		sci := vk.SamplerCreateInfo {
			sType        = .SAMPLER_CREATE_INFO,
			magFilter    = filter,
			minFilter    = filter,
			mipmapMode   = .LINEAR,
			addressModeU = address[desc.address_u],
			addressModeV = address[desc.address_v],
			addressModeW = .CLAMP_TO_EDGE,
			maxLod       = vk.LOD_CLAMP_NONE,
		}
		check(vk.CreateSampler(d.vk_device, &sci, nil, &smp)) or_return
		samplers[i] = {sampler = smp}
	}
	writes := [2]vk.WriteDescriptorSet {
		{sType = .WRITE_DESCRIPTOR_SET, dstSet = d.set, dstBinding = 0, descriptorCount = u32(len(images)), descriptorType = .SAMPLED_IMAGE, pImageInfo = &images[0]},
		{sType = .WRITE_DESCRIPTOR_SET, dstSet = d.set, dstBinding = 2, descriptorCount = MAX_SAMPLERS, descriptorType = .SAMPLER, pImageInfo = &samplers[0]},
	}
	vk.UpdateDescriptorSets(d.vk_device, len(writes), &writes[0], 0, nil)
	return .None
}

// Points a texture slot's table entries at a texture's view: the texture
// table's if it is sampled, the storage table's if it is stored. Called with
// d.mutex held: the caller isn't using the slot in work still in flight.
_table_set :: proc(d: ^Device, slot: int, row: ^Texture_Row) {
	info := vk.DescriptorImageInfo {
		imageView   = row.view,
		imageLayout = .GENERAL,
	}
	writes: [2]vk.WriteDescriptorSet
	n: u32
	if .Sampled in row.usage {
		writes[n] = {sType = .WRITE_DESCRIPTOR_SET, dstSet = d.set, dstBinding = 0, dstArrayElement = u32(slot), descriptorCount = 1, descriptorType = .SAMPLED_IMAGE, pImageInfo = &info}
		n += 1
	}
	if .Storage in row.usage {
		writes[n] = {sType = .WRITE_DESCRIPTOR_SET, dstSet = d.set, dstBinding = 1, dstArrayElement = u32(slot), descriptorCount = 1, descriptorType = .STORAGE_IMAGE, pImageInfo = &info}
		n += 1
	}
	vk.UpdateDescriptorSets(d.vk_device, n, &writes[0], 0, nil)
}

_device_wait_idle :: proc(d: ^Device) {
	if d.vk_device != nil do vk.DeviceWaitIdle(d.vk_device)
}

_device_destroy :: proc(d: ^Device) {
	if d.vk_device != nil {
		if d.setup_pool != 0 do vk.DestroyCommandPool(d.vk_device, d.setup_pool, nil)
		delete(d.setup_cmds)
		delete(d.pending)
		delete(d.setup_barriers)
		for smp in d.samplers do if smp != 0 do vk.DestroySampler(d.vk_device, smp, nil)
		if d.set_pool != 0 do vk.DestroyDescriptorPool(d.vk_device, d.set_pool, nil)
		if d.set_layout != 0 do vk.DestroyDescriptorSetLayout(d.vk_device, d.set_layout, nil)
		if d.layout != 0 do vk.DestroyPipelineLayout(d.vk_device, d.layout, nil)
		if d.semaphore != 0 do vk.DestroySemaphore(d.vk_device, d.semaphore, nil)
		vk.DestroyDevice(d.vk_device, nil)
	}
	if d.messenger != 0 do vk.DestroyDebugUtilsMessengerEXT(d.instance, d.messenger, nil)
	if d.instance != nil do vk.DestroyInstance(d.instance, nil)
	if d.lib != nil do dynlib.unload_library(d.lib)
}

// The first memory type in `bits` with all of `want`; with `prefer` too
// where there is one.
@(private = "file")
memory_type :: proc(d: ^Device, bits: u32, want, prefer: vk.MemoryPropertyFlags) -> (u32, bool) {
	found, ok := u32(0), false
	for i in 0 ..< d.memory.memoryTypeCount {
		if bits & (1 << i) == 0 do continue
		flags := d.memory.memoryTypes[i].propertyFlags
		if want + prefer <= flags do return i, true
		if !ok && want <= flags do found, ok = i, true
	}
	return found, ok
}

// Begins a setup command buffer for the submit that reaches `point`, holding
// every pending texture's first layout transition (UNDEFINED to GENERAL) in
// one barrier, and marks those textures ready at `point`. Each is before the
// stages its usage allows, and the clear of device_init's zeros, of
// everything after it on the queue. The buffer is one a finished
// submit is done with, or a new one, so it never waits. Called with d.mutex
// held; the caller records anything else, ends it and submits it.
@(private = "file")
setup_begin :: proc(d: ^Device, point: u64) -> (cmd: vk.CommandBuffer, err: Error) {
	done := _completed(d)
	free := -1
	for s, i in d.setup_cmds {
		if s.point <= done {
			free = i
			break
		}
	}
	if free < 0 {
		ai := vk.CommandBufferAllocateInfo {
			sType              = .COMMAND_BUFFER_ALLOCATE_INFO,
			commandPool        = d.setup_pool,
			level              = .PRIMARY,
			commandBufferCount = 1,
		}
		made: vk.CommandBuffer
		check(vk.AllocateCommandBuffers(d.vk_device, &ai, &made)) or_return
		append(&d.setup_cmds, Setup_Cmd{cmd = made})
		free = len(d.setup_cmds) - 1
	}
	s := &d.setup_cmds[free]
	s.point = point
	bi := vk.CommandBufferBeginInfo {
		sType = .COMMAND_BUFFER_BEGIN_INFO,
		flags = {.ONE_TIME_SUBMIT},
	}
	vk.BeginCommandBuffer(s.cmd, &bi)
	clear(&d.setup_barriers)
	for slot in d.pending {
		row := &d.textures[slot]
		row.ready = point
		dst, writes, reads := stage_masks(usage_stages(row.usage))
		append(&d.setup_barriers, vk.ImageMemoryBarrier2 {
			sType = .IMAGE_MEMORY_BARRIER_2,
			dstStageMask = dst + {.CLEAR},
			dstAccessMask = writes + reads,
			oldLayout = .UNDEFINED,
			newLayout = .GENERAL,
			srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
			dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
			image = row.image,
			subresourceRange = {aspectMask = row.aspect, levelCount = vk.REMAINING_MIP_LEVELS, layerCount = vk.REMAINING_ARRAY_LAYERS},
		})
	}
	clear(&d.pending)
	di := vk.DependencyInfo {
		sType                   = .DEPENDENCY_INFO,
		imageMemoryBarrierCount = u32(len(d.setup_barriers)),
		pImageMemoryBarriers    = raw_data(d.setup_barriers),
	}
	vk.CmdPipelineBarrier2(s.cmd, &di)
	return s.cmd, .None
}

// The image a texture of `desc` is, checked against what the device can
// make; sets the row's format and aspect.
@(private = "file")
image_info :: proc(d: ^Device, row: ^Texture_Row, desc: Texture_Desc) -> (ici: vk.ImageCreateInfo, err: Error) {
	row.vk_format = VK_FORMAT[desc.format]
	// A multisampled image is only ever an attachment: other usages can
	// narrow the sample counts a format allows.
	usage := vk.ImageUsageFlags{} if row.samples > 1 else {.TRANSFER_SRC, .TRANSFER_DST}
	if .Color_Target in desc.usage do usage += {.COLOR_ATTACHMENT}
	if .Depth_Target in desc.usage do usage += {.DEPTH_STENCIL_ATTACHMENT}
	if .Sampled in desc.usage do usage += {.SAMPLED}
	if .Storage in desc.usage do usage += {.STORAGE}
	row.aspect = {.DEPTH} if desc.format == .D32_Float else {.COLOR}
	ici = vk.ImageCreateInfo {
		sType         = .IMAGE_CREATE_INFO,
		imageType     = .D2,
		format        = row.vk_format,
		extent        = {desc.width, desc.height, 1},
		mipLevels     = row.levels,
		arrayLayers   = max(row.layers, 1),
		samples       = sample_flags(row.samples),
		tiling        = .OPTIMAL,
		usage         = usage,
		sharingMode   = .EXCLUSIVE,
		initialLayout = .UNDEFINED,
	}
	// Formats beyond Vulkan's mandatory ones (R16_UNORM) may be missing, and
	// a format's sample counts are its own.
	ifp: vk.ImageFormatProperties
	if vk.GetPhysicalDeviceImageFormatProperties(d.physical, ici.format, ici.imageType, ici.tiling, ici.usage, ici.flags, &ifp) != .SUCCESS do return ici, .Missing_Feature
	if !(ici.samples <= ifp.sampleCounts) do return ici, .Missing_Feature
	return ici, .None
}

_texture_create :: proc(d: ^Device, row: ^Texture_Row, desc: Texture_Desc) -> Error {
	ici := image_info(d, row, desc) or_return
	check(vk.CreateImage(d.vk_device, &ici, nil, &row.image)) or_return
	// Its memory is a range of a block of textures, at the image's
	// alignment, in a memory type the image takes.
	req: vk.MemoryRequirements
	vk.GetImageMemoryRequirements(d.vk_device, row.image, &req)
	align := max(int(req.alignment), SLAB_ALIGN)
	span := (int(req.size) + align - 1) &~ (align - 1)
	block, offset, range := block_take(d, .Gpu_Only, span, align, true, req.memoryTypeBits) or_return
	row.block, row.range, row.span = block, range, span
	check(vk.BindImageMemory(d.vk_device, row.image, d.blocks[block].memory, vk.DeviceSize(offset))) or_return
	image_views(d, row, desc) or_return
	// UNDEFINED to GENERAL, once, with the next submit (setup_begin); the
	// image stays in GENERAL.
	append(&d.pending, u16(intrinsics.ptr_sub(row, &d.textures[0])))
	return .None
}

// A texture's view, and a colour target's per level and layer.
@(private = "file")
image_views :: proc(d: ^Device, row: ^Texture_Row, desc: Texture_Desc) -> Error {
	layers := max(row.layers, 1)
	vci := vk.ImageViewCreateInfo {
		sType = .IMAGE_VIEW_CREATE_INFO,
		image = row.image,
		viewType = .D2_ARRAY if row.layers > 0 else .D2,
		format = row.vk_format,
		subresourceRange = {aspectMask = row.aspect, levelCount = row.levels, layerCount = layers},
	}
	check(vk.CreateImageView(d.vk_device, &vci, nil, &row.view)) or_return
	// A colour attachment's view is 2D, of one level and layer.
	if .Color_Target in desc.usage && (row.levels > 1 || row.layers > 0) {
		row.target_views = make([]vk.ImageView, row.levels * layers, d.allocator)
		vci.viewType = .D2
		for l in 0 ..< row.levels do for a in 0 ..< layers {
			vci.subresourceRange = {aspectMask = row.aspect, baseMipLevel = l, levelCount = 1, baseArrayLayer = a, layerCount = 1}
			check(vk.CreateImageView(d.vk_device, &vci, nil, &row.target_views[l * layers + a])) or_return
		}
	}
	return .None
}

// What an image of `ici` needs of memory, asked without making one, and
// whether it must have memory of its own.
@(private = "file")
image_requirements :: proc(d: ^Device, ici: ^vk.ImageCreateInfo) -> (vk.MemoryRequirements, bool) {
	ded := vk.MemoryDedicatedRequirements{sType = .MEMORY_DEDICATED_REQUIREMENTS}
	req := vk.MemoryRequirements2{sType = .MEMORY_REQUIREMENTS_2, pNext = &ded}
	info := vk.DeviceImageMemoryRequirements{sType = .DEVICE_IMAGE_MEMORY_REQUIREMENTS, pCreateInfo = ici}
	vk.GetDeviceImageMemoryRequirements(d.vk_device, &info, &req)
	return req.memoryRequirements, bool(ded.requiresDedicatedAllocation)
}

_texture_types :: proc(d: ^Device) -> u32 {
	return d.texture_types
}

// The memory types a heap can be in: a device-local one every texture oplat
// admits takes, from each format with all the usages it allows, with each
// alone (a device may sample a format it can't render), and as a target of
// four samples.
@(private = "file")
texture_types :: proc(d: ^Device) -> u32 {
	types := ~u32(0)
	for f in Format do if f != .Invalid && f not_in FORMATS_BC {
		target := Texture_Usage{.Depth_Target} if f == .D32_Float else {.Color_Target}
		storage := Texture_Usage{.Storage} if f == .RGBA8_Unorm || f == .RGBA16_Float else {}
		usages := [5]Texture_Usage{target + storage + {.Sampled}, target, {.Sampled}, storage, target}
		for usage, k in usages {
			if usage == {} do continue
			row: Texture_Row
			desc := Texture_Desc{width = 64, height = 64, format = f, usage = usage, levels = 1, samples = 4 if k == len(usages) - 1 else 1}
			row.samples = desc.samples
			row.levels = 1
			ici, err := image_info(d, &row, desc)
			if err != .None do continue // not one this device makes
			req, own := image_requirements(d, &ici)
			if own do continue
			types &= req.memoryTypeBits
		}
	}
	t, ok := memory_type(d, types, {.DEVICE_LOCAL}, {})
	return 1 << t if ok else 0
}

_texture_size_align :: proc(d: ^Device, desc: Texture_Desc) -> (size, align: int, err: Error) {
	row := Texture_Row{levels = desc.levels, samples = desc.samples, layers = desc.layers}
	ici := image_info(d, &row, desc) or_return
	req, own := image_requirements(d, &ici)
	if own || req.memoryTypeBits & _texture_types(d) == 0 do return 0, 0, .Missing_Feature
	return int(req.size), int(req.alignment), .None
}

_texture_place :: proc(d: ^Device, row: ^Texture_Row, desc: Texture_Desc, heap: ^Block_Row, offset: int) -> Error {
	ici := image_info(d, row, desc) or_return
	req, own := image_requirements(d, &ici)
	if own || req.memoryTypeBits & (1 << heap.memory_type) == 0 do return .Missing_Feature
	assert(offset >= 0 && offset % int(req.alignment) == 0 && int(req.size) <= heap.size - offset, "a placed texture is at its alignment, inside its heap")
	check(vk.CreateImage(d.vk_device, &ici, nil, &row.image)) or_return
	check(vk.BindImageMemory(d.vk_device, row.image, heap.memory, vk.DeviceSize(offset))) or_return
	// Its layout changes with texture_init, in a recorder.
	return image_views(d, row, desc)
}

// A view of one level of `of`'s image, every layer; the view's row holds no
// image or memory of its own, so _texture_destroy frees only the view.
_texture_view :: proc(d: ^Device, row: ^Texture_Row, of: ^Texture_Row, level: u32) -> Error {
	vci := vk.ImageViewCreateInfo {
		sType = .IMAGE_VIEW_CREATE_INFO,
		image = of.image,
		viewType = .D2_ARRAY if of.layers > 0 else .D2,
		format = of.vk_format,
		subresourceRange = {aspectMask = of.aspect, baseMipLevel = level, levelCount = 1, layerCount = max(of.layers, 1)},
	}
	row.vk_format, row.aspect = of.vk_format, of.aspect
	return check(vk.CreateImageView(d.vk_device, &vci, nil, &row.view))
}

_texture_destroy :: proc(d: ^Device, row: ^Texture_Row) {
	if row.image != 0 && row.ready == 0 && !row.placed {
		// Made since the last submit: its transition hasn't been recorded,
		// and now won't be. (A placed texture's is texture_init's.)
		slot := u16(intrinsics.ptr_sub(row, &d.textures[0]))
		for s, i in d.pending {
			if s == slot {
				unordered_remove(&d.pending, i)
				break
			}
		}
	} else if row.ready > 0 && row.ready > _completed(d) {
		// The caller waited for every point that used the texture; the
		// submit its transition rode may still be running if none did. A
		// texture no submit carried (a view, or the zeros of a device_init
		// that failed, with no device to ask) has nothing to wait for.
		_wait(d, row.ready, max(u64))
	}
	if row.view != 0 do vk.DestroyImageView(d.vk_device, row.view, nil)
	for v in row.target_views do if v != 0 do vk.DestroyImageView(d.vk_device, v, nil)
	delete(row.target_views, d.allocator)
	if row.image != 0 do vk.DestroyImage(d.vk_device, row.image, nil)
	row.backend = {}
}

_block_create :: proc(d: ^Device, row: ^Block_Row, types: u32) -> Error {
	if row.images {
		// Textures' memory: no buffer over it, so nothing aliases an image,
		// in the first device-local type the textures opening it take.
		type, ok := memory_type(d, types, {.DEVICE_LOCAL}, {})
		if !ok do return .Out_Of_Memory
		mai := vk.MemoryAllocateInfo {
			sType           = .MEMORY_ALLOCATE_INFO,
			allocationSize  = vk.DeviceSize(row.size),
			memoryTypeIndex = type,
		}
		check(vk.AllocateMemory(d.vk_device, &mai, nil, &row.memory)) or_return
		row.memory_type = type
		return .None
	}
	bci := vk.BufferCreateInfo {
		sType       = .BUFFER_CREATE_INFO,
		size        = vk.DeviceSize(row.size),
		usage       = {.SHADER_DEVICE_ADDRESS, .STORAGE_BUFFER, .INDEX_BUFFER, .TRANSFER_SRC, .TRANSFER_DST},
		sharingMode = .EXCLUSIVE,
	}
	check(vk.CreateBuffer(d.vk_device, &bci, nil, &row.buffer)) or_return
	req: vk.MemoryRequirements
	vk.GetBufferMemoryRequirements(d.vk_device, row.buffer, &req)
	want, prefer: vk.MemoryPropertyFlags
	switch row.kind {
	case .Gpu_Only:
		want = {.DEVICE_LOCAL}
	case .Cpu_Write:
		// Device-local where the device maps it (resizable BAR, or a small BAR
		// heap), else system memory.
		want, prefer = {.HOST_VISIBLE, .HOST_COHERENT}, {.DEVICE_LOCAL}
	case .Cpu_Read:
		want, prefer = {.HOST_VISIBLE, .HOST_COHERENT}, {.HOST_CACHED}
	}
	mafi := vk.MemoryAllocateFlagsInfo {
		sType = .MEMORY_ALLOCATE_FLAGS_INFO,
		flags = {.DEVICE_ADDRESS},
	}
	mai := vk.MemoryAllocateInfo {
		sType          = .MEMORY_ALLOCATE_INFO,
		pNext          = &mafi,
		allocationSize = req.size,
	}
	// A type out of room (a 256 MB BAR heap without resizable BAR, shared
	// with other processes) gives way to the next that has `want`.
	bits := req.memoryTypeBits
	for {
		type, ok := memory_type(d, bits, want, prefer)
		if !ok do return .Out_Of_Memory
		mai.memoryTypeIndex = type
		res := vk.AllocateMemory(d.vk_device, &mai, nil, &row.memory)
		if res == .SUCCESS {
			row.memory_type = type
			break
		}
		if res != .ERROR_OUT_OF_DEVICE_MEMORY && res != .ERROR_OUT_OF_HOST_MEMORY do return check(res)
		bits &~= 1 << type
	}
	check(vk.BindBufferMemory(d.vk_device, row.buffer, row.memory, 0)) or_return
	if row.kind != .Gpu_Only {
		p: rawptr
		check(vk.MapMemory(d.vk_device, row.memory, 0, vk.DeviceSize(row.size), {}, &p)) or_return
		row.cpu = ([^]u8)(p)
	}
	bdai := vk.BufferDeviceAddressInfo {
		sType  = .BUFFER_DEVICE_ADDRESS_INFO,
		buffer = row.buffer,
	}
	row.gpu = Gpu_Ptr(vk.GetBufferDeviceAddress(d.vk_device, &bdai))
	return .None
}

_block_destroy :: proc(d: ^Device, row: ^Block_Row) {
	if row.buffer != 0 do vk.DestroyBuffer(d.vk_device, row.buffer, nil)
	if row.memory != 0 do vk.FreeMemory(d.vk_device, row.memory, nil)
	row.backend = {}
	row.cpu = nil
}

@(private = "file")
module :: proc(d: ^Device, s: Shader) -> (vk.ShaderModule, Error) {
	if len(s.spirv) == 0 || len(s.spirv) % 4 != 0 || s.spirv_entry == "" do return 0, .Bad_Shader
	smci := vk.ShaderModuleCreateInfo {
		sType    = .SHADER_MODULE_CREATE_INFO,
		codeSize = len(s.spirv),
		pCode    = (^u32)(raw_data(s.spirv)),
	}
	m: vk.ShaderModule
	if vk.CreateShaderModule(d.vk_device, &smci, nil, &m) != .SUCCESS do return 0, .Bad_Shader
	return m, .None
}

_pipeline_create :: proc(d: ^Device, row: ^Pipeline_Row, desc: Graphics_Pipeline_Desc) -> Error {
	vs := module(d, desc.vertex) or_return
	defer vk.DestroyShaderModule(d.vk_device, vs, nil)
	fs := module(d, desc.fragment) or_return
	defer vk.DestroyShaderModule(d.vk_device, fs, nil)
	stages := [2]vk.PipelineShaderStageCreateInfo {
		{sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.VERTEX}, module = vs, pName = cstring_of(desc.vertex.spirv_entry)},
		{sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.FRAGMENT}, module = fs, pName = cstring_of(desc.fragment.spirv_entry)},
	}
	formats: [MAX_COLOR_TARGETS]vk.Format
	blends: [MAX_COLOR_TARGETS]vk.PipelineColorBlendAttachmentState
	n: u32
	for c in desc.colors {
		if c.format == .Invalid do break
		formats[n] = VK_FORMAT[c.format]
		write: vk.ColorComponentFlags
		if .R not_in c.keep do write += {.R}
		if .G not_in c.keep do write += {.G}
		if .B not_in c.keep do write += {.B}
		if .A not_in c.keep do write += {.A}
		blends[n] = {
			blendEnable         = b32(c.blend),
			srcColorBlendFactor = VK_BLEND[c.src_color],
			dstColorBlendFactor = VK_BLEND[c.dst_color],
			colorBlendOp        = .ADD,
			srcAlphaBlendFactor = VK_BLEND[c.src_alpha],
			dstAlphaBlendFactor = VK_BLEND[c.dst_alpha],
			alphaBlendOp        = .ADD,
			colorWriteMask      = write,
		}
		n += 1
	}
	vertex_input := vk.PipelineVertexInputStateCreateInfo {
		sType = .PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
	}
	assembly := vk.PipelineInputAssemblyStateCreateInfo {
		sType    = .PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
		topology = .TRIANGLE_LIST,
	}
	viewport := vk.PipelineViewportStateCreateInfo {
		sType         = .PIPELINE_VIEWPORT_STATE_CREATE_INFO,
		viewportCount = 1,
		scissorCount  = 1,
	}
	// With the viewport's flip (GPU_LAYOUT.md), Vulkan's counter-clockwise
	// is counter-clockwise in clip space, +Y up.
	cull := [Cull]vk.CullModeFlags {
		.None  = {},
		.Back  = {.BACK},
		.Front = {.FRONT},
	}
	raster := vk.PipelineRasterizationStateCreateInfo {
		sType       = .PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
		polygonMode = .FILL,
		cullMode    = cull[desc.cull],
		frontFace   = .COUNTER_CLOCKWISE if desc.front == .Counter_Clockwise else .CLOCKWISE,
		lineWidth   = 1,
	}
	multisample := vk.PipelineMultisampleStateCreateInfo {
		sType                = .PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
		rasterizationSamples = sample_flags(row.samples),
	}
	blend := vk.PipelineColorBlendStateCreateInfo {
		sType           = .PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
		attachmentCount = n,
		pAttachments    = &blends[0],
	}
	depth_stencil := vk.PipelineDepthStencilStateCreateInfo {
		sType            = .PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
		depthTestEnable  = desc.depth_format != .Invalid,
		depthWriteEnable = b32(desc.depth.write),
		depthCompareOp   = VK_COMPARE[desc.depth.compare],
	}
	dynamic_states := [2]vk.DynamicState{.VIEWPORT, .SCISSOR}
	dynamic_state := vk.PipelineDynamicStateCreateInfo {
		sType             = .PIPELINE_DYNAMIC_STATE_CREATE_INFO,
		dynamicStateCount = len(dynamic_states),
		pDynamicStates    = &dynamic_states[0],
	}
	rendering := vk.PipelineRenderingCreateInfo {
		sType                   = .PIPELINE_RENDERING_CREATE_INFO,
		colorAttachmentCount    = n,
		pColorAttachmentFormats = &formats[0],
		depthAttachmentFormat   = VK_FORMAT[desc.depth_format],
	}
	gpci := vk.GraphicsPipelineCreateInfo {
		sType               = .GRAPHICS_PIPELINE_CREATE_INFO,
		pNext               = &rendering,
		stageCount          = len(stages),
		pStages             = &stages[0],
		pVertexInputState   = &vertex_input,
		pInputAssemblyState = &assembly,
		pViewportState      = &viewport,
		pRasterizationState = &raster,
		pMultisampleState   = &multisample,
		pDepthStencilState  = &depth_stencil,
		pColorBlendState    = &blend,
		pDynamicState       = &dynamic_state,
		layout              = d.layout,
	}
	if vk.CreateGraphicsPipelines(d.vk_device, 0, 1, &gpci, nil, &row.pipeline) != .SUCCESS do return .Bad_Pipeline
	return .None
}

_pipeline_destroy :: proc(d: ^Device, row: ^Pipeline_Row) {
	if row.pipeline != 0 do vk.DestroyPipeline(d.vk_device, row.pipeline, nil)
	row.backend = {}
}

// The workgroup size is the SPIR-V's own; Compute_Row keeps it for Metal.
_compute_create :: proc(d: ^Device, row: ^Compute_Row, desc: Compute_Pipeline_Desc) -> Error {
	size := desc.group_size
	if size.x > d.max_group.x || size.y > d.max_group.y || size.z > d.max_group.z || u64(size.x) * u64(size.y) * u64(size.z) > u64(d.max_group_invocations) {
		fmt.eprintfln("gpu: workgroup size %v is past this device's limits (%v, %d invocations)", size, d.max_group, d.max_group_invocations)
		return .Bad_Pipeline
	}
	cs := module(d, desc.shader) or_return
	defer vk.DestroyShaderModule(d.vk_device, cs, nil)
	cpci := vk.ComputePipelineCreateInfo {
		sType  = .COMPUTE_PIPELINE_CREATE_INFO,
		stage  = {sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.COMPUTE}, module = cs, pName = cstring_of(desc.shader.spirv_entry)},
		layout = d.layout,
	}
	if vk.CreateComputePipelines(d.vk_device, 0, 1, &cpci, nil, &row.pipeline) != .SUCCESS do return .Bad_Pipeline
	return .None
}

_compute_destroy :: proc(d: ^Device, row: ^Compute_Row) {
	if row.pipeline != 0 do vk.DestroyPipeline(d.vk_device, row.pipeline, nil)
	row.backend = {}
}

@(private = "file")
cstring_of :: proc(s: string) -> cstring {
	b := make([]u8, len(s) + 1, context.temp_allocator)
	copy(b, s)
	return cstring(&b[0])
}

_recorder_init :: proc(r: ^Recorder) -> Error {
	d := r.device
	pci := vk.CommandPoolCreateInfo {
		sType            = .COMMAND_POOL_CREATE_INFO,
		flags            = {.TRANSIENT},
		queueFamilyIndex = d.family,
	}
	check(vk.CreateCommandPool(d.vk_device, &pci, nil, &r.pool)) or_return
	ai := vk.CommandBufferAllocateInfo {
		sType              = .COMMAND_BUFFER_ALLOCATE_INFO,
		commandPool        = r.pool,
		level              = .PRIMARY,
		commandBufferCount = 1,
	}
	r.inits = make([dynamic]u16, 0, 8, d.allocator)
	r.init_barriers = make([dynamic]vk.ImageMemoryBarrier2, 0, 8, d.allocator)
	return check(vk.AllocateCommandBuffers(d.vk_device, &ai, &r.cmd))
}

_recorder_destroy :: proc(r: ^Recorder) {
	if r.queries != 0 do vk.DestroyQueryPool(r.device.vk_device, r.queries, nil)
	if r.pool != 0 do vk.DestroyCommandPool(r.device.vk_device, r.pool, nil)
	delete(r.inits)
	delete(r.init_barriers)
}

_begin :: proc(r: ^Recorder) {
	clear(&r.inits)
	vk.ResetCommandPool(r.device.vk_device, r.pool, {})
	bi := vk.CommandBufferBeginInfo {
		sType = .COMMAND_BUFFER_BEGIN_INFO,
		flags = {.ONE_TIME_SUBMIT},
	}
	vk.BeginCommandBuffer(r.cmd, &bi)
	vk.CmdBindDescriptorSets(r.cmd, .GRAPHICS, r.device.layout, 0, 1, &r.device.set, 0, nil)
	vk.CmdBindDescriptorSets(r.cmd, .COMPUTE, r.device.layout, 0, 1, &r.device.set, 0, nil)
}

_pass_begin :: proc(r: ^Recorder, pass: Pass) {
	flush_inits(r)
	d := r.device
	attachments: [MAX_COLOR_TARGETS]vk.RenderingAttachmentInfo
	n: u32
	for c in pass.colors {
		if c.texture == 0 do break
		tex := &d.textures[slots_check(&d.texture_slots, u32(c.texture))]
		attachments[n] = {
			sType = .RENDERING_ATTACHMENT_INFO,
			imageView = tex.target_views[c.level * max(tex.layers, 1) + c.layer] if tex.target_views != nil else tex.view,
			imageLayout = .GENERAL,
			loadOp = VK_LOAD[c.load],
			storeOp = VK_STORE[c.store],
			clearValue = {color = {float32 = c.clear}},
		}
		if c.resolve != 0 {
			attachments[n].resolveMode = {.AVERAGE}
			attachments[n].resolveImageView = d.textures[slots_check(&d.texture_slots, u32(c.resolve))].view
			attachments[n].resolveImageLayout = .GENERAL
		}
		n += 1
	}
	w, h := r.pass_width, r.pass_height
	ri := vk.RenderingInfo {
		sType = .RENDERING_INFO,
		renderArea = {extent = {w, h}},
		layerCount = 1,
		colorAttachmentCount = n,
		pColorAttachments = &attachments[0],
	}
	depth: vk.RenderingAttachmentInfo
	if pass.depth.texture != 0 {
		tex := &d.textures[slots_check(&d.texture_slots, u32(pass.depth.texture))]
		depth = {
			sType = .RENDERING_ATTACHMENT_INFO,
			imageView = tex.view,
			imageLayout = .GENERAL,
			loadOp = VK_LOAD[pass.depth.load],
			storeOp = VK_STORE[pass.depth.store],
			clearValue = {depthStencil = {depth = pass.depth.clear}},
		}
		ri.pDepthAttachment = &depth
	}
	if r.pass_timed {
		if r.queries == 0 {
			qci := vk.QueryPoolCreateInfo {
				sType      = .QUERY_POOL_CREATE_INFO,
				queryType  = .TIMESTAMP,
				queryCount = 2 * MAX_TIMED_PASSES,
			}
			err := check(vk.CreateQueryPool(d.vk_device, &qci, nil, &r.queries))
			assert(err == .None, "vkCreateQueryPool failed")
		}
		// Reset once per recording, before its first timed pass.
		if r.timed_n == 0 do vk.CmdResetQueryPool(r.cmd, r.queries, 0, 2 * MAX_TIMED_PASSES)
		vk.CmdWriteTimestamp2(r.cmd, {.TOP_OF_PIPE}, r.queries, u32(2 * r.timed_n))
	}
	vk.CmdBeginRendering(r.cmd, &ri)
	_viewport(r, {0, 0, i32(w), i32(h)})
	scissor := vk.Rect2D {
		extent = {w, h},
	}
	vk.CmdSetScissor(r.cmd, 0, 1, &scissor)
}

_pass_end :: proc(r: ^Recorder) {
	vk.CmdEndRendering(r.cmd)
	// Written once everything before it is done.
	if r.pass_timed do vk.CmdWriteTimestamp2(r.cmd, {.BOTTOM_OF_PIPE}, r.queries, u32(2 * r.timed_n + 1))
}

// +Y up: the viewport starts at the rectangle's bottom row and runs upward.
_viewport :: proc(r: ^Recorder, rect: Rect) {
	viewport := vk.Viewport {
		x        = f32(rect.x),
		y        = f32(rect.y + rect.height),
		width    = f32(rect.width),
		height   = -f32(rect.height),
		minDepth = 0,
		maxDepth = 1,
	}
	vk.CmdSetViewport(r.cmd, 0, 1, &viewport)
}

_scissor :: proc(r: ^Recorder, x, y, width, height: u32) {
	rect := vk.Rect2D {
		offset = {i32(x), i32(y)},
		extent = {width, height},
	}
	vk.CmdSetScissor(r.cmd, 0, 1, &rect)
}

_draw :: proc(r: ^Recorder, row: ^Pipeline_Row, bind: bool, push: []u8, vertex_count, instance_count, first_vertex, first_instance: u32) {
	if bind do vk.CmdBindPipeline(r.cmd, .GRAPHICS, row.pipeline)
	if len(push) > 0 do vk.CmdPushConstants(r.cmd, r.device.layout, {.VERTEX, .FRAGMENT, .COMPUTE}, 0, u32(len(push)), raw_data(push))
	vk.CmdDraw(r.cmd, vertex_count, instance_count, first_vertex, first_instance)
}

_draw_indexed :: proc(r: ^Recorder, row: ^Pipeline_Row, bind: bool, push: []u8, slab: ^Block_Row, offset: int, index_type: Index_Type, index_count, instance_count: u32, base_vertex: i32, first_instance: u32) {
	if bind do vk.CmdBindPipeline(r.cmd, .GRAPHICS, row.pipeline)
	if len(push) > 0 do vk.CmdPushConstants(r.cmd, r.device.layout, {.VERTEX, .FRAGMENT, .COMPUTE}, 0, u32(len(push)), raw_data(push))
	vk.CmdBindIndexBuffer(r.cmd, slab.buffer, vk.DeviceSize(offset), VK_INDEX[index_type])
	vk.CmdDrawIndexed(r.cmd, index_count, instance_count, 0, base_vertex, first_instance)
}

// Binds the pipeline every time: a compute binding outlives passes on Vulkan
// but not Metal's encoders, so there is nothing worth keeping.
_dispatch :: proc(r: ^Recorder, row: ^Compute_Row, push: []u8, groups: [3]u32) {
	flush_inits(r)
	vk.CmdBindPipeline(r.cmd, .COMPUTE, row.pipeline)
	if len(push) > 0 do vk.CmdPushConstants(r.cmd, r.device.layout, {.VERTEX, .FRAGMENT, .COMPUTE}, 0, u32(len(push)), raw_data(push))
	vk.CmdDispatch(r.cmd, groups.x, groups.y, groups.z)
}

// The stages a texture of `usage` can be used in: copies, and what its
// usage allows (storage images are compute's alone, GPU_LAYOUT.md).
@(private = "file")
usage_stages :: proc(usage: Texture_Usage) -> Stages {
	s := Stages{.Copy}
	if .Color_Target in usage do s += {.Color_Output}
	if .Depth_Target in usage do s += {.Depth_Output}
	if .Sampled in usage do s += {.Vertex, .Fragment, .Compute}
	if .Storage in usage do s += {.Compute}
	return s
}

// A stage set's pipeline stages, and the writes and reads it makes there.
@(private = "file")
stage_masks :: proc(s: Stages) -> (stages: vk.PipelineStageFlags2, writes, reads: vk.AccessFlags2) {
	if .Color_Output in s {
		stages += {.COLOR_ATTACHMENT_OUTPUT}
		writes += {.COLOR_ATTACHMENT_WRITE}
		reads += {.COLOR_ATTACHMENT_READ}
	}
	if .Depth_Output in s {
		stages += {.EARLY_FRAGMENT_TESTS, .LATE_FRAGMENT_TESTS}
		writes += {.DEPTH_STENCIL_ATTACHMENT_WRITE}
		reads += {.DEPTH_STENCIL_ATTACHMENT_READ}
	}
	// Reads through a pointer are storage-buffer reads.
	if .Vertex in s {
		stages += {.INDEX_INPUT, .VERTEX_SHADER}
		writes += {.SHADER_STORAGE_WRITE}
		reads += {.INDEX_READ, .SHADER_SAMPLED_READ, .SHADER_STORAGE_READ}
	}
	if .Fragment in s {
		stages += {.FRAGMENT_SHADER}
		writes += {.SHADER_STORAGE_WRITE}
		reads += {.SHADER_SAMPLED_READ, .SHADER_STORAGE_READ}
	}
	// Storage images and writes through pointers are storage accesses.
	if .Compute in s {
		stages += {.COMPUTE_SHADER}
		writes += {.SHADER_STORAGE_WRITE}
		reads += {.SHADER_SAMPLED_READ, .SHADER_STORAGE_READ}
	}
	if .Copy in s {
		stages += {.COPY}
		writes += {.TRANSFER_WRITE}
		reads += {.TRANSFER_READ}
	}
	if .Host in s {
		stages += {.HOST}
		writes += {.HOST_WRITE}
		reads += {.HOST_READ}
	}
	return
}

// The earlier stages' writes are made available, and visible to the later
// stages' reads and writes.
_barrier :: proc(r: ^Recorder, before, after: Stages) {
	src_stages, src_writes, _ := stage_masks(before)
	dst_stages, dst_writes, dst_reads := stage_masks(after)
	// texture_init's layout changes, ordered as this barrier orders: after
	// the earlier stages' work on their bytes, before the later stages the
	// texture can be used in. A barrier before the host alone orders no GPU
	// use, so they wait for the next one (or the next pass, dispatch, copy
	// or submit).
	inits: []vk.ImageMemoryBarrier2
	if !(after <= {.Host}) {
		init_src, init_writes, _ := stage_masks(before - {.Host})
		inits = init_barriers(r, init_src, init_writes, after)
	}
	mb := vk.MemoryBarrier2 {
		sType         = .MEMORY_BARRIER_2,
		srcStageMask  = src_stages,
		srcAccessMask = src_writes,
		dstStageMask  = dst_stages,
		dstAccessMask = dst_reads + dst_writes,
	}
	// The host's writes before a submit are visible to all its commands.
	memory := !(before <= {.Host})
	if !memory && len(inits) == 0 do return
	di := vk.DependencyInfo {
		sType                   = .DEPENDENCY_INFO,
		memoryBarrierCount      = 1 if memory else 0,
		pMemoryBarriers         = &mb,
		imageMemoryBarrierCount = u32(len(inits)),
		pImageMemoryBarriers    = raw_data(inits),
	}
	vk.CmdPipelineBarrier2(r.cmd, &di)
}

// The layout changes of the textures texture_init named since the last
// barrier, from UNDEFINED, discarding what their bytes held, to GENERAL,
// ordered after `src` and before those of the stages `after` each texture
// can be used in; the list is emptied.
@(private = "file")
init_barriers :: proc(r: ^Recorder, src: vk.PipelineStageFlags2, src_access: vk.AccessFlags2, after: Stages) -> []vk.ImageMemoryBarrier2 {
	d := r.device
	clear(&r.init_barriers)
	for slot in r.inits {
		row := &d.textures[slot]
		dst, writes, reads := stage_masks(after & usage_stages(row.usage))
		append(&r.init_barriers, vk.ImageMemoryBarrier2 {
			sType = .IMAGE_MEMORY_BARRIER_2,
			srcStageMask = src,
			srcAccessMask = src_access,
			dstStageMask = dst,
			dstAccessMask = writes + reads,
			oldLayout = .UNDEFINED,
			newLayout = .GENERAL,
			srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
			dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
			image = row.image,
			subresourceRange = {aspectMask = row.aspect, levelCount = vk.REMAINING_MIP_LEVELS, layerCount = vk.REMAINING_ARRAY_LAYERS},
		})
	}
	clear(&r.inits)
	return r.init_barriers[:]
}

// texture_init's textures with no barrier after them: their bytes are taken
// as fresh, so nothing before orders them, and every stage after that can
// use them waits.
@(private = "file")
flush_inits :: proc(r: ^Recorder) {
	if len(r.inits) == 0 do return
	inits := init_barriers(r, {}, {}, ~Stages{})
	di := vk.DependencyInfo {
		sType                   = .DEPENDENCY_INFO,
		imageMemoryBarrierCount = u32(len(inits)),
		pImageMemoryBarriers    = raw_data(inits),
	}
	vk.CmdPipelineBarrier2(r.cmd, &di)
}

_texture_init :: proc(r: ^Recorder, slot: int) {
	append(&r.inits, u16(slot))
}

// Rows packed tightly: a row length of 0 is the region's width.
@(private = "file")
buffer_image_copy :: proc(tex: ^Texture_Row, offset: int, region: Texture_Region) -> vk.BufferImageCopy {
	return {
		bufferOffset = vk.DeviceSize(offset),
		imageSubresource = {aspectMask = tex.aspect, mipLevel = region.level, baseArrayLayer = region.layer, layerCount = 1},
		imageOffset = {i32(region.x), i32(region.y), 0},
		imageExtent = {region.width, region.height, 1},
	}
}

_copy_buffer_to_texture :: proc(r: ^Recorder, slab: ^Block_Row, offset: int, tex: ^Texture_Row, region: Texture_Region) {
	flush_inits(r)
	copy := buffer_image_copy(tex, offset, region)
	vk.CmdCopyBufferToImage(r.cmd, slab.buffer, tex.image, .GENERAL, 1, &copy)
}

_copy_texture_to_texture :: proc(r: ^Recorder, from: ^Texture_Row, region: Texture_Region, into: ^Texture_Row, at: Texture_Region) {
	flush_inits(r)
	copy := vk.ImageCopy {
		srcSubresource = {aspectMask = from.aspect, mipLevel = region.level, baseArrayLayer = region.layer, layerCount = 1},
		srcOffset = {i32(region.x), i32(region.y), 0},
		dstSubresource = {aspectMask = into.aspect, mipLevel = at.level, baseArrayLayer = at.layer, layerCount = 1},
		dstOffset = {i32(at.x), i32(at.y), 0},
		extent = {region.width, region.height, 1},
	}
	vk.CmdCopyImage(r.cmd, from.image, .GENERAL, into.image, .GENERAL, 1, &copy)
}

_copy_buffer_to_buffer :: proc(r: ^Recorder, from: ^Block_Row, from_at: int, into: ^Block_Row, into_at: int, size: int) {
	flush_inits(r)
	copy := vk.BufferCopy {
		srcOffset = vk.DeviceSize(from_at),
		dstOffset = vk.DeviceSize(into_at),
		size      = vk.DeviceSize(size),
	}
	vk.CmdCopyBuffer(r.cmd, from.buffer, into.buffer, 1, &copy)
}

_copy_texture_to_buffer :: proc(r: ^Recorder, tex: ^Texture_Row, slab: ^Block_Row, offset: int, region: Texture_Region) {
	flush_inits(r)
	copy := buffer_image_copy(tex, offset, region)
	vk.CmdCopyImageToBuffer(r.cmd, tex.image, .GENERAL, slab.buffer, 1, &copy)
}

_submit :: proc(r: ^Recorder, point: u64) {
	flush_inits(r)
	d := r.device
	waits: [MAX_ACQUIRED]vk.SemaphoreSubmitInfo
	signals: [MAX_ACQUIRED + 1]vk.SemaphoreSubmitInfo
	swapchains: [MAX_ACQUIRED]vk.SwapchainKHR
	presents: [MAX_ACQUIRED]vk.Semaphore
	n := r.acquired_n
	for i in 0 ..< n {
		row := &d.surfaces[slots_check(&d.surface_slots, u32(r.acquired[i]))]
		image := r.images[i]
		// Presenting needs the image's writes done (and a headless one's
		// copies out); nothing after it in the queue waits for it.
		stages := surface_stages(row)
		image_barrier(r.cmd, row.images[image], .GENERAL, .PRESENT_SRC_KHR, stages, {.COLOR_ATTACHMENT_WRITE}, {}, {})
		// Only the work that touches the image waits for it to be acquired.
		waits[i] = {sType = .SEMAPHORE_SUBMIT_INFO, semaphore = row.image_acquire[image], stageMask = stages}
		row.acquire_point[image] = point
		signals[i + 1] = {sType = .SEMAPHORE_SUBMIT_INFO, semaphore = row.image_present[image], stageMask = {.ALL_COMMANDS}}
		swapchains[i], presents[i] = row.swapchain, row.image_present[image]
	}
	vk.EndCommandBuffer(r.cmd)
	signals[0] = {sType = .SEMAPHORE_SUBMIT_INFO, semaphore = d.semaphore, value = point, stageMask = {.ALL_COMMANDS}}
	// The textures made since the last submit, transitioned ahead of r's
	// commands in the same batch.
	cbis: [2]vk.CommandBufferSubmitInfo
	nc := 0
	if len(d.pending) > 0 {
		setup, err := setup_begin(d, point)
		assert(err == .None, "vkAllocateCommandBuffers failed")
		vk.EndCommandBuffer(setup)
		cbis[0] = {sType = .COMMAND_BUFFER_SUBMIT_INFO, commandBuffer = setup}
		nc = 1
	}
	cbis[nc] = {sType = .COMMAND_BUFFER_SUBMIT_INFO, commandBuffer = r.cmd}
	si := vk.SubmitInfo2 {
		sType                    = .SUBMIT_INFO_2,
		waitSemaphoreInfoCount   = u32(n),
		pWaitSemaphoreInfos      = &waits[0],
		commandBufferInfoCount   = u32(nc + 1),
		pCommandBufferInfos      = &cbis[0],
		signalSemaphoreInfoCount = u32(n + 1),
		pSignalSemaphoreInfos    = &signals[0],
	}
	err := check(vk.QueueSubmit2(d.queue, 1, &si, 0))
	assert(err == .None, "vkQueueSubmit2 failed")
	if n == 0 do return
	results: [MAX_ACQUIRED]vk.Result
	pi := vk.PresentInfoKHR {
		sType              = .PRESENT_INFO_KHR,
		waitSemaphoreCount = u32(n),
		pWaitSemaphores    = &presents[0],
		swapchainCount     = u32(n),
		pSwapchains        = &swapchains[0],
		pImageIndices      = &r.images[0],
		pResults           = &results[0],
	}
	// Each present carries its frame number, for surface_wait.
	ids: [MAX_ACQUIRED]u64
	present_ids := vk.PresentIdKHR {
		sType          = .PRESENT_ID_KHR,
		swapchainCount = u32(n),
		pPresentIds    = &ids[0],
	}
	if d.present_wait {
		for i in 0 ..< n do ids[i] = d.surfaces[slots_check(&d.surface_slots, u32(r.acquired[i]))].frames
		pi.pNext = &present_ids
	}
	vk.QueuePresentKHR(d.queue, &pi)
	for i in 0 ..< n {
		if results[i] != .SUCCESS {
			d.surfaces[slots_check(&d.surface_slots, u32(r.acquired[i]))].stale = true
		}
	}
}

// The submit is done, so its timestamps are there.
_pass_ticks :: proc(r: ^Recorder, out: [][2]u64) {
	n := u32(2 * len(out))
	err := check(vk.GetQueryPoolResults(r.device.vk_device, r.queries, 0, n, int(n) * 8, raw_data(out), 8, {._64, .WAIT}))
	assert(err == .None, "vkGetQueryPoolResults failed")
}

_wait :: proc(d: ^Device, point: u64, timeout_ns: u64) -> bool {
	value := point
	wi := vk.SemaphoreWaitInfo {
		sType          = .SEMAPHORE_WAIT_INFO,
		semaphoreCount = 1,
		pSemaphores    = &d.semaphore,
		pValues        = &value,
	}
	return vk.WaitSemaphores(d.vk_device, &wi, timeout_ns) == .SUCCESS
}

_completed :: proc(d: ^Device) -> u64 {
	value: u64
	vk.GetSemaphoreCounterValue(d.vk_device, d.semaphore, &value)
	return value
}

// A surface image's layout change, ordered after `src` and before `dst`.
@(private = "file")
image_barrier :: proc(cmd: vk.CommandBuffer, image: vk.Image, old, new: vk.ImageLayout, src: vk.PipelineStageFlags2, src_access: vk.AccessFlags2, dst: vk.PipelineStageFlags2, dst_access: vk.AccessFlags2) {
	ib := vk.ImageMemoryBarrier2 {
		sType = .IMAGE_MEMORY_BARRIER_2,
		srcStageMask = src,
		srcAccessMask = src_access,
		dstStageMask = dst,
		dstAccessMask = dst_access,
		oldLayout = old,
		newLayout = new,
		srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		image = image,
		subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}
	di := vk.DependencyInfo {
		sType                   = .DEPENDENCY_INFO,
		imageMemoryBarrierCount = 1,
		pImageMemoryBarriers    = &ib,
	}
	vk.CmdPipelineBarrier2(cmd, &di)
}

_surface_create :: proc(d: ^Device, row: ^Surface_Row, desc: Surface_Desc) -> Error {
	if !d.has_swapchain || (desc.display == nil) != (desc.surface == nil) do return .No_Surface
	if desc.display == nil {
		if !d.has_headless do return .No_Surface
		hci := vk.HeadlessSurfaceCreateInfoEXT {
			sType = .HEADLESS_SURFACE_CREATE_INFO_EXT,
		}
		if vk.CreateHeadlessSurfaceEXT(d.instance, &hci, nil, &row.vk_surface) != .SUCCESS do return .No_Surface
	} else {
		if !d.has_platform do return .No_Surface
		when ODIN_OS == .Windows {
			wci := vk.Win32SurfaceCreateInfoKHR {
				sType     = .WIN32_SURFACE_CREATE_INFO_KHR,
				hinstance = vk.HINSTANCE(desc.display),
				hwnd      = vk.HWND(desc.surface),
			}
			if vk.CreateWin32SurfaceKHR(d.instance, &wci, nil, &row.vk_surface) != .SUCCESS do return .No_Surface
		} else {
			wci := vk.WaylandSurfaceCreateInfoKHR {
				sType   = .WAYLAND_SURFACE_CREATE_INFO_KHR,
				display = (^vk.wl_display)(desc.display),
				surface = (^vk.wl_surface)(desc.surface),
			}
			if vk.CreateWaylandSurfaceKHR(d.instance, &wci, nil, &row.vk_surface) != .SUCCESS do return .No_Surface
		}
	}
	supported: b32
	vk.GetPhysicalDeviceSurfaceSupportKHR(d.physical, d.family, row.vk_surface, &supported)
	if !supported do return .No_Surface

	// B8G8R8A8_UNORM where the surface takes it, as SDL_GPU's SDR swapchain.
	n: u32
	vk.GetPhysicalDeviceSurfaceFormatsKHR(d.physical, row.vk_surface, &n, nil)
	formats := make([]vk.SurfaceFormatKHR, n, context.temp_allocator)
	vk.GetPhysicalDeviceSurfaceFormatsKHR(d.physical, row.vk_surface, &n, raw_data(formats))
	for f in formats {
		if f.colorSpace != .SRGB_NONLINEAR do continue
		if f.format == .B8G8R8A8_UNORM {
			row.format, row.vk_format, row.color_space = .BGRA8_Unorm, f.format, f.colorSpace
			break
		}
		if f.format == .R8G8B8A8_UNORM && row.format == .Invalid {
			row.format, row.vk_format, row.color_space = .RGBA8_Unorm, f.format, f.colorSpace
		}
	}
	if row.format == .Invalid do return .No_Surface

	want: vk.PresentModeKHR
	switch desc.present {
	case .Fifo:
		want = .FIFO
	case .Mailbox:
		want = .MAILBOX
	case .Immediate:
		want = .IMMEDIATE
	}
	row.mode = .FIFO
	vk.GetPhysicalDeviceSurfacePresentModesKHR(d.physical, row.vk_surface, &n, nil)
	modes := make([]vk.PresentModeKHR, n, context.temp_allocator)
	vk.GetPhysicalDeviceSurfacePresentModesKHR(d.physical, row.vk_surface, &n, raw_data(modes))
	for m in modes do if m == want do row.mode = want

	sci := vk.SemaphoreCreateInfo {
		sType = .SEMAPHORE_CREATE_INFO,
	}
	check(vk.CreateSemaphore(d.vk_device, &sci, nil, &row.spare)) or_return
	for i in 0 ..< MAX_SWAPCHAIN_IMAGES {
		check(vk.CreateSemaphore(d.vk_device, &sci, nil, &row.image_acquire[i])) or_return
		check(vk.CreateSemaphore(d.vk_device, &sci, nil, &row.image_present[i])) or_return
	}
	return .None
}

_surface_destroy :: proc(d: ^Device, row: ^Surface_Row) {
	vk.DeviceWaitIdle(d.vk_device)
	swapchain_release(d, row)
	if row.swapchain != 0 do vk.DestroySwapchainKHR(d.vk_device, row.swapchain, nil)
	if row.spare != 0 do vk.DestroySemaphore(d.vk_device, row.spare, nil)
	for i in 0 ..< MAX_SWAPCHAIN_IMAGES {
		if row.image_acquire[i] != 0 do vk.DestroySemaphore(d.vk_device, row.image_acquire[i], nil)
		if row.image_present[i] != 0 do vk.DestroySemaphore(d.vk_device, row.image_present[i], nil)
	}
	if row.vk_surface != 0 do vk.DestroySurfaceKHR(d.instance, row.vk_surface, nil)
	row.backend = {}
}

@(private = "file")
swapchain_release :: proc(d: ^Device, row: ^Surface_Row) {
	for i in 0 ..< row.image_count do vk.DestroyImageView(d.vk_device, row.views[i], nil)
	row.image_count = 0
}

// Makes the swapchain at width x height, or the size the surface sets, waiting
// for the device first so no image of the old one is in use. False when the
// surface has no area (a minimized window).
@(private = "file")
swapchain_build :: proc(d: ^Device, row: ^Surface_Row, width, height: u32) -> bool {
	vk.DeviceWaitIdle(d.vk_device)
	caps: vk.SurfaceCapabilitiesKHR
	if vk.GetPhysicalDeviceSurfaceCapabilitiesKHR(d.physical, row.vk_surface, &caps) != .SUCCESS do return false
	extent := caps.currentExtent
	if extent.width == max(u32) {
		extent = {
			clamp(width, caps.minImageExtent.width, caps.maxImageExtent.width),
			clamp(height, caps.minImageExtent.height, caps.maxImageExtent.height),
		}
	}
	if extent.width == 0 || extent.height == 0 do return false
	count := caps.minImageCount + 1
	if caps.maxImageCount > 0 do count = min(count, caps.maxImageCount)
	count = min(count, MAX_SWAPCHAIN_IMAGES)
	usage := vk.ImageUsageFlags{.COLOR_ATTACHMENT}
	// Only a headless surface's images are copied from (tests); a window's keep
	// whatever a copy source would cost.
	if row.headless && .TRANSFER_SRC in caps.supportedUsageFlags do usage += {.TRANSFER_SRC}
	alpha := vk.CompositeAlphaFlagsKHR{.OPAQUE}
	if alpha > caps.supportedCompositeAlpha || caps.supportedCompositeAlpha == {} {
		for a in vk.CompositeAlphaFlagKHR do if a in caps.supportedCompositeAlpha {
			alpha = {a}
			break
		}
	}
	old := row.swapchain
	sci := vk.SwapchainCreateInfoKHR {
		sType            = .SWAPCHAIN_CREATE_INFO_KHR,
		surface          = row.vk_surface,
		minImageCount    = count,
		imageFormat      = row.vk_format,
		imageColorSpace  = row.color_space,
		imageExtent      = extent,
		imageArrayLayers = 1,
		imageUsage       = usage,
		imageSharingMode = .EXCLUSIVE,
		preTransform     = caps.currentTransform,
		compositeAlpha   = alpha,
		presentMode      = row.mode,
		clipped          = true,
		oldSwapchain     = old,
	}
	swapchain: vk.SwapchainKHR
	if vk.CreateSwapchainKHR(d.vk_device, &sci, nil, &swapchain) != .SUCCESS do return false
	swapchain_release(d, row)
	if old != 0 do vk.DestroySwapchainKHR(d.vk_device, old, nil)
	row.swapchain = swapchain
	row.base_frame = row.frames
	n: u32
	vk.GetSwapchainImagesKHR(d.vk_device, swapchain, &n, nil)
	if n > MAX_SWAPCHAIN_IMAGES {
		// It may make more images than asked for; acquire could then return
		// an index past the tables.
		fmt.eprintln("gpu: the swapchain has", n, "images, more than", MAX_SWAPCHAIN_IMAGES)
		return false
	}
	vk.GetSwapchainImagesKHR(d.vk_device, swapchain, &n, &row.images[0])
	for i in 0 ..< n {
		vci := vk.ImageViewCreateInfo {
			sType = .IMAGE_VIEW_CREATE_INFO,
			image = row.images[i],
			viewType = .D2,
			format = row.vk_format,
			subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}
		if vk.CreateImageView(d.vk_device, &vci, nil, &row.views[i]) != .SUCCESS do return false
		row.image_count = i + 1
	}
	row.width, row.height, row.asked, row.stale = extent.width, extent.height, {width, height}, false
	return true
}

// Waits for the present carrying `frame` to be shown, on the swapchain made
// since. A lost or out-of-date swapchain shows nothing more: done.
_surface_wait :: proc(d: ^Device, row: ^Surface_Row, frame: u64, timeout_ns: u64) -> bool {
	if !d.present_wait || row.swapchain == 0 || frame <= row.base_frame do return true
	#partial switch vk.WaitForPresentKHR(d.vk_device, row.swapchain, frame, timeout_ns) {
	case .TIMEOUT:
		return false
	}
	return true
}

_acquire :: proc(r: ^Recorder, row: ^Surface_Row, tex: ^Texture_Row, width, height: u32) -> (u32, bool) {
	d := r.device
	if row.swapchain == 0 || row.stale || row.asked != {width, height} {
		if !swapchain_build(d, row, width, height) do return 0, false
	}
	// The spare was last waited on by an earlier submit; until that is done it
	// can't be signalled again (VUID-vkAcquireNextImageKHR-semaphore-01779).
	if row.spare_point > _completed(d) do return 0, false
	image: u32
	#partial switch vk.AcquireNextImageKHR(d.vk_device, row.swapchain, 0, row.spare, 0, &image) {
	case .SUCCESS:
	case .SUBOPTIMAL_KHR:
		row.stale = true
	case .ERROR_OUT_OF_DATE_KHR:
		row.stale = true
		return 0, false
	case:
		return 0, false // NOT_READY or TIMEOUT: no image yet
	}
	row.spare, row.image_acquire[image] = row.image_acquire[image], row.spare
	row.spare_point, row.acquire_point[image] = row.acquire_point[image], 0
	tex.image, tex.view, tex.vk_format, tex.aspect = row.images[image], row.views[image], row.vk_format, {.COLOR}
	tex.width, tex.height, tex.format = row.width, row.height, row.format
	// After the acquire semaphore's wait, at the same stages; before them.
	stages := surface_stages(row)
	access := vk.AccessFlags2{.COLOR_ATTACHMENT_READ, .COLOR_ATTACHMENT_WRITE}
	if row.headless do access += {.TRANSFER_READ}
	image_barrier(r.cmd, row.images[image], .UNDEFINED, .GENERAL, stages, {}, stages, access)
	return image, true
}

// The stages that touch a surface's image: a pass's colour output, and a
// headless surface's copies out.
@(private = "file")
surface_stages :: proc(row: ^Surface_Row) -> vk.PipelineStageFlags2 {
	return {.COLOR_ATTACHMENT_OUTPUT, .COPY} if row.headless else {.COLOR_ATTACHMENT_OUTPUT}
}
