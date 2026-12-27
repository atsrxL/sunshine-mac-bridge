<script setup>
import { onMounted, ref, watch } from 'vue'
import {
  Plus,
  Shield,
  Trash2,
  TriangleAlert,
} from '@lucide/vue'
import Checkbox from '../../Checkbox.vue'

const props = defineProps({
  config: {
    type: Object,
    required: true,
  },
})

const MAX_CLIENTS = 128

const RESOLUTION_PRESETS = [
  { label: '1920 × 1080', width: 1920, height: 1080 },
  { label: '2560 × 1440', width: 2560, height: 1440 },
  { label: '2560 × 1600', width: 2560, height: 1600 },
  { label: '3040 × 1904', width: 3040, height: 1904 },
  { label: '3840 × 2160', width: 3840, height: 2160 },
]

const isFollowClient = (cfg) => Number(cfg.width) === 0 && Number(cfg.height) === 0

const resolutionMode = ref(isFollowClient(props.config) ? 'follow' : 'custom')
const lastCustomResolution = ref({
  width: Number(props.config.width) > 0 ? Number(props.config.width) : 2560,
  height: Number(props.config.height) > 0 ? Number(props.config.height) : 1440,
})
const pairedClientNames = ref([])

watch(
  () => props.config,
  (next) => {
    if (!next) {
      return
    }
    if (isFollowClient(next)) {
      resolutionMode.value = 'follow'
    } else {
      resolutionMode.value = 'custom'
      if (Number(next.width) > 0 && Number(next.height) > 0) {
        lastCustomResolution.value = {
          width: Number(next.width),
          height: Number(next.height),
        }
      }
    }
  },
)

onMounted(async () => {
  try {
    const response = await fetch('./api/clients/list')
    if (!response.ok) {
      return
    }
    const data = await response.json()
    if (data && data.status === true && Array.isArray(data.named_certs)) {
      const names = data.named_certs
        .map((client) => (typeof client?.name === 'string' ? client.name : ''))
        .filter((name) => name.length > 0)
      pairedClientNames.value = Array.from(new Set(names)).sort((a, b) => a.localeCompare(b))
    }
  } catch (e) {
    console.debug('VirtualDisplay: unable to load paired clients list', e)
  }
})

function onResolutionModeChange() {
  if (resolutionMode.value === 'follow') {
    if (Number(props.config.width) > 0 && Number(props.config.height) > 0) {
      lastCustomResolution.value = {
        width: Number(props.config.width),
        height: Number(props.config.height),
      }
    }
    props.config.width = 0
    props.config.height = 0
  } else {
    props.config.width = lastCustomResolution.value.width
    props.config.height = lastCustomResolution.value.height
  }
}

function applyPreset(preset) {
  resolutionMode.value = 'custom'
  lastCustomResolution.value = { width: preset.width, height: preset.height }
  props.config.width = preset.width
  props.config.height = preset.height
}

function addClientOverride() {
  if (!Array.isArray(props.config.clients)) {
    props.config.clients = []
  }
  if (props.config.clients.length >= MAX_CLIENTS) {
    return
  }
  props.config.clients.push({
    name: '',
    sizeMode: 'follow',
    width: 0,
    height: 0,
    hiDPI: null,
  })
}

/** @brief Seed a newly selected fixed size without discarding edits when switching back and forth. */
function onClientModeChange(client) {
  if (client.sizeMode === 'fixed' && isFollowClient(client)) {
    client.width = lastCustomResolution.value.width
    client.height = lastCustomResolution.value.height
  }
}

function removeClientOverride(index) {
  props.config.clients.splice(index, 1)
}
</script>

<template>
  <div id="virtual-display" class="config-page">
    <!-- Always-on recovery & crash protection notice -->
    <div class="alert alert-info d-flex align-items-start gap-2 mb-4" role="alert">
      <Shield :size="20" class="icon flex-shrink-0 mt-1" />
      <div>
        <div class="fw-semibold">{{ $t('config.macos_display_safety_title') }}</div>
        <div class="small">{{ $t('config.macos_display_safety_desc') }}</div>
      </div>
    </div>

    <!-- Enable Virtual Display (!paused) -->
    <div class="mb-3">
      <Checkbox
        id="macos_display_enabled"
        locale-prefix="config"
        v-model="props.config.enabled"
        default="true"
      ></Checkbox>
      <div class="alert alert-warning d-flex align-items-start gap-2 mt-2 mb-0" role="alert" v-if="!props.config.enabled">
        <TriangleAlert :size="18" class="icon flex-shrink-0 mt-1" />
        <span>{{ $t('config.macos_display_paused_warning') }}</span>
      </div>
    </div>

    <Checkbox
      class="mb-3"
      id="macos_display_jump_exclusive"
      locale-prefix="config"
      v-model="props.config.jumpExclusive"
      default="true"
    ></Checkbox>

    <!-- Soft-disable physical displays -->
    <div class="mb-3">
      <Checkbox
        id="macos_display_disconnect_physical"
        locale-prefix="config"
        v-model="props.config.disconnectPhysical"
        default="false"
      ></Checkbox>
      <div class="alert alert-warning d-flex align-items-start gap-2 mt-2 mb-0" role="alert" v-if="props.config.disconnectPhysical">
        <TriangleAlert :size="18" class="icon flex-shrink-0 mt-1" />
        <span>{{ $t('config.macos_display_disconnect_physical_warning') }}</span>
      </div>
    </div>

    <hr>

    <!-- Default Resolution (0,0 = follow client) -->
    <div class="mb-3">
      <label for="macos_display_resolution_mode" class="form-label">{{ $t('config.macos_display_resolution') }}</label>
      <select
        id="macos_display_resolution_mode"
        class="form-select"
        v-model="resolutionMode"
        @change="onResolutionModeChange"
      >
        <option value="follow">{{ $t('config.macos_display_resolution_follow') }}</option>
        <option value="custom">{{ $t('config.macos_display_resolution_custom') }}</option>
      </select>
      <div class="form-text">{{ $t('config.macos_display_resolution_desc') }}</div>

      <div class="mt-3 ps-3 border-start" v-if="resolutionMode === 'custom'">
        <div class="row g-3">
          <div class="col-sm-6">
            <label for="macos_display_width" class="form-label">{{ $t('config.macos_display_width') }}</label>
            <input
              id="macos_display_width"
              type="number"
              class="form-control font-monospace"
              min="0"
              max="7680"
              step="2"
              placeholder="2560"
              v-model.number="props.config.width"
            />
          </div>
          <div class="col-sm-6">
            <label for="macos_display_height" class="form-label">{{ $t('config.macos_display_height') }}</label>
            <input
              id="macos_display_height"
              type="number"
              class="form-control font-monospace"
              min="0"
              max="4320"
              step="2"
              placeholder="1440"
              v-model.number="props.config.height"
            />
          </div>
        </div>
        <div class="d-flex flex-wrap align-items-center gap-2 mt-2">
          <span class="form-text mt-0 me-1">{{ $t('config.macos_display_presets') }}:</span>
          <button
            v-for="preset in RESOLUTION_PRESETS"
            :key="preset.label"
            type="button"
            class="btn btn-sm btn-outline-secondary font-monospace"
            @click="applyPreset(preset)"
          >
            {{ preset.label }}
          </button>
        </div>
        <div class="form-text mt-2">{{ $t('config.macos_display_resolution_constraints') }}</div>
      </div>
    </div>

    <!-- Refresh Rate (60 / 120 experimental) -->
    <div class="mb-3">
      <label for="macos_display_fps" class="form-label">{{ $t('config.macos_display_fps') }}</label>
      <select id="macos_display_fps" class="form-select" v-model.number="props.config.fps">
        <option :value="60">{{ $t('config.macos_display_fps_60') }}</option>
        <option :value="120">{{ $t('config.macos_display_fps_120') }}</option>
      </select>
      <div class="form-text">{{ $t('config.macos_display_fps_desc') }}</div>
      <div class="alert alert-warning d-flex align-items-start gap-2 mt-2 mb-0" role="alert" v-if="Number(props.config.fps) === 120">
        <TriangleAlert :size="18" class="icon flex-shrink-0 mt-1" />
        <span>{{ $t('config.macos_display_fps_experimental_warning') }}</span>
      </div>
    </div>

    <!-- HiDPI -->
    <Checkbox
      class="mb-3"
      id="macos_display_hidpi"
      locale-prefix="config"
      v-model="props.config.hiDPI"
      default="true"
    ></Checkbox>

    <hr>

    <!-- Per-Client Overrides -->
    <div id="macos_display_clients" class="mb-3 d-flex flex-column">
      <label class="form-label">{{ $t('config.macos_display_clients') }}</label>
      <div class="form-text mb-2">{{ $t('config.macos_display_clients_desc') }}</div>

      <datalist id="macos-display-paired-clients">
        <option v-for="name in pairedClientNames" :key="name" :value="name"></option>
      </datalist>

      <div class="text-muted small mb-2" v-if="!props.config.clients || props.config.clients.length === 0">
        {{ $t('config.macos_display_clients_empty') }}
      </div>

      <div class="table-responsive" v-else>
        <table class="table align-middle">
          <thead>
            <tr>
              <th scope="col">{{ $t('config.macos_display_client_name') }}</th>
              <th scope="col" class="dimension-col">{{ $t('config.macos_display_client_resolution') }}</th>
              <th scope="col" class="scaling-col">{{ $t('config.macos_display_client_scaling') }}</th>
              <th scope="col" class="action-col"></th>
            </tr>
          </thead>
          <tbody>
            <tr v-for="(client, index) in props.config.clients" :key="index">
              <td>
                <input
                  type="text"
                  class="form-control"
                  list="macos-display-paired-clients"
                  :placeholder="$t('config.macos_display_client_name_placeholder')"
                  v-model="client.name"
                />
              </td>
              <td>
                <select
                  class="form-select client-resolution-mode"
                  :aria-label="$t('config.macos_display_client_resolution')"
                  v-model="client.sizeMode"
                  @change="onClientModeChange(client)"
                >
                  <option value="follow">{{ $t('config.macos_display_resolution_follow') }}</option>
                  <option value="fixed">{{ $t('config.macos_display_resolution_custom') }}</option>
                  <option value="inherit">{{ $t('config.macos_display_client_inherit') }}</option>
                </select>
                <div v-if="client.sizeMode === 'fixed'" class="d-flex align-items-center gap-1 mt-2">
                  <input
                    type="number"
                    class="form-control font-monospace"
                    :aria-label="$t('config.macos_display_client_width')"
                    min="640"
                    max="7680"
                    step="2"
                    v-model.number="client.width"
                  />
                  <span aria-hidden="true">×</span>
                  <input
                    type="number"
                    class="form-control font-monospace"
                    :aria-label="$t('config.macos_display_client_height')"
                    min="480"
                    max="4320"
                    step="2"
                    v-model.number="client.height"
                  />
                </div>
              </td>
              <td>
                <select
                  class="form-select client-scaling"
                  :aria-label="$t('config.macos_display_client_scaling')"
                  v-model="client.hiDPI"
                >
                  <option :value="null">{{ $t('config.macos_display_client_inherit') }}</option>
                  <option :value="true">{{ $t('config.macos_display_client_hidpi') }}</option>
                  <option :value="false">{{ $t('config.macos_display_client_native') }}</option>
                </select>
              </td>
              <td class="text-end">
                <button
                  type="button"
                  class="btn btn-danger"
                  :title="$t('config.macos_display_client_remove')"
                  :aria-label="$t('config.macos_display_client_remove')"
                  @click="removeClientOverride(index)"
                >
                  <Trash2 :size="16" />
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <div>
        <button
          type="button"
          class="btn btn-success mt-1"
          :disabled="props.config.clients && props.config.clients.length >= MAX_CLIENTS"
          @click="addClientOverride"
        >
          <Plus :size="16" class="icon" /> {{ $t('config.macos_display_client_add') }}
        </button>
      </div>
    </div>
  </div>
</template>

<style scoped>
.dimension-col {
  width: 17rem;
  min-width: 15rem;
}

.scaling-col {
  width: 11rem;
  min-width: 10rem;
}

.action-col {
  width: 3.5rem;
}
</style>
