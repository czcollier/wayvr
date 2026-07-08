use glam::Vec3A;
use openxr::{self as xr, CompositionLayerFlags};
use smallvec::{SmallVec, smallvec};
use std::f32::consts::PI;
use xr::EyeVisibility;

use super::{CompositionLayer, XrState, helpers, swapchain::WlxSwapchain};
use crate::{
    backend::openxr::{
        helpers::next_chain_insert,
        swapchain::{SwapchainOpts, WlxSwapchainImage, create_swapchain},
    },
    state::AppState,
    windowing::window::OverlayWindowData,
};

#[derive(Default)]
pub struct OpenXrOverlayData {
    last_visible: bool,
    pub(super) swapchain: Option<WlxSwapchain>,
    pub(super) init: bool,
    pub(super) cur_visible: bool,
    color_bias_khr: Option<Box<xr::sys::CompositionLayerColorScaleBiasKHR>>,
}

impl OverlayWindowData<OpenXrOverlayData> {
    pub(super) fn ensure_swapchain_acquire<'a>(
        &'a mut self,
        app: &AppState,
        xr: &'a XrState,
        extent: [u32; 2],
        stereo: bool,
    ) -> anyhow::Result<WlxSwapchainImage> {
        let array_size = if stereo { 2 } else { 1 };

        if let Some(swapchain) = self.data.swapchain.as_mut()
            && swapchain.extent == extent
            && swapchain.array_size == array_size
        {
            return swapchain.acquire_wait_image();
        }

        log::debug!(
            "{}: recreating swapchain at {}x{}x{}",
            self.config.name,
            extent[0],
            extent[1],
            array_size,
        );
        let mut swapchain = create_swapchain(
            xr,
            app.gfx.clone(),
            extent,
            array_size,
            SwapchainOpts::new(),
        )?;
        let tgt = swapchain.acquire_wait_image()?;
        self.data.swapchain = Some(swapchain);
        Ok(tgt)
    }

    pub(super) fn present<'a>(
        &'a mut self,
        xr: &'a XrState,
    ) -> anyhow::Result<SmallVec<[CompositionLayer<'a>; 2]>> {
        let mut layers = SmallVec::new_const();

        let Some(swapchain) = self.data.swapchain.as_mut() else {
            log::trace!("{}: no swapchain", self.config.name);
            return Ok(layers);
        };
        if !swapchain.ever_acquired {
            log::warn!("{}: swapchain not rendered", self.config.name);
            return Ok(layers);
        }
        swapchain.ensure_image_released()?;

        // overlays without active_state don't get queued for present
        let state = self.config.active_state.as_ref().unwrap();

        let sub_images: SmallVec<[_; 2]> = if swapchain.array_size > 1 {
            smallvec![
                (swapchain.get_subimage(0), EyeVisibility::LEFT),
                (swapchain.get_subimage(1), EyeVisibility::RIGHT),
            ]
        } else {
            smallvec![(swapchain.get_subimage(0), EyeVisibility::BOTH),]
        };

        let transform = state.transform * self.config.backend.frame_meta().unwrap().transform; // contract

        let aspect_ratio = swapchain.extent[0] as f32 / swapchain.extent[1] as f32;
        log::info!(
            "swapchain extent: {}x{} → aspect_ratio={:.3}",
            swapchain.extent[0],
            swapchain.extent[1],
            aspect_ratio,
        );
        let (scale_x, scale_y) = if aspect_ratio < 1.0 {
            let major = transform.matrix3.col(0).length();
            (major * aspect_ratio, major)
        } else {
            let major = transform.matrix3.col(1).length();
            (major, major / aspect_ratio)
        };

        let flags = if state.additive {
            CompositionLayerFlags::BLEND_TEXTURE_SOURCE_ALPHA
        } else {
            CompositionLayerFlags::BLEND_TEXTURE_SOURCE_ALPHA
                | CompositionLayerFlags::UNPREMULTIPLIED_ALPHA
        };

        if let Some(h_curvature) = state.curvature {
            let radius = scale_x / (2.0 * PI * h_curvature);
            let quat = helpers::transform_to_norm_quat(&transform);
            let center_point = transform.translation + quat.mul_vec3a(Vec3A::Z * radius);
            let posef = helpers::translation_rotation_to_posef(center_point, quat);

            try_update_color_scale_bias(xr, &mut self.data.color_bias_khr, state.alpha);

            let v_curvature = state.vertical_curvature;
            let use_sphere = v_curvature > 0.001
                && xr
                    .instance
                    .exts()
                    .khr_composition_layer_equirect2
                    .is_some();

            if use_sphere {
                // Spherical curvature: "apply the cylinder calculation in both directions."
                //
                // The horizontal cylinder:
                //   - axis at center_point (pushed behind screen by cylinder radius R)
                //   - R = scale_x / (2π × h_curvature)
                //   - content arc-length proportional horizontally
                //
                // Sphere: same axis, same R, adds vertical curvature.
                //   - center at center_point, radius = R (sphere surface coincides with screen)
                //   - upper_v = (π × h_curvature / aspect_ratio) × v_curvature
                //     → v_curvature=1.0: arc-length proportional vertically = no added stretch
                //     → v_curvature>1.0: more vertical dome, some stretch
                //
                // Viewer is ~84% off-center from sphere axis (same as cylinder).
                // This gives genuine depth-based curvature: sphere corners are physically
                // closer to the viewer than cylinder corners at the same content position.
                //
                // Equirect2 texture distortion from off-center viewing is ~6% at the top
                // at v_curvature=1.0 — acceptable for a productivity desktop.

                let h_angle = 2.0 * PI * h_curvature;
                let upper_v = (PI * h_curvature / aspect_ratio * v_curvature).min(PI / 2.0);
                let lower_v = -upper_v;

                log::info!(
                    "equirect2 sphere: center_point={:.2?} radius={:.2} \
                     h={:.1}° upper_v={:.1}°",
                    center_point,
                    radius,
                    h_angle.to_degrees(),
                    upper_v.to_degrees(),
                );

                for sub_image in sub_images {
                    let mut eq = xr::CompositionLayerEquirect2KHR::new()
                        .layer_flags(flags)
                        .pose(posef)              // center_point + cylinder quat, same as cylinder
                        .sub_image(sub_image.0)
                        .eye_visibility(sub_image.1)
                        .space(&xr.stage)
                        .radius(radius)           // cylinder radius — sphere surface at screen position
                        .central_horizontal_angle(h_angle)
                        .upper_vertical_angle(upper_v)
                        .lower_vertical_angle(lower_v);

                    if let Some(color_bias_khr) = self.data.color_bias_khr.as_mut() {
                        unsafe {
                            let raw = next_chain_insert!(eq, color_bias_khr);
                            eq = xr::CompositionLayerEquirect2KHR::from_raw(raw);
                        }
                    }

                    layers.push(CompositionLayer::Equirect2(eq));
                }
            } else {
                // Horizontal-only cylinder (existing behaviour / extension fallback).
                let angle = 2.0 * (scale_x / (2.0 * radius));

                for sub_image in sub_images {
                    let mut cylinder = xr::CompositionLayerCylinderKHR::new()
                        .layer_flags(flags)
                        .pose(posef)
                        .sub_image(sub_image.0)
                        .eye_visibility(sub_image.1)
                        .space(&xr.stage)
                        .radius(radius)
                        .central_angle(angle)
                        .aspect_ratio(aspect_ratio);

                    if let Some(color_bias_khr) = self.data.color_bias_khr.as_mut() {
                        unsafe {
                            let raw = next_chain_insert!(cylinder, color_bias_khr);
                            cylinder = xr::CompositionLayerCylinderKHR::from_raw(raw);
                        }
                    }

                    layers.push(CompositionLayer::Cylinder(cylinder));
                }
            }
        } else {
            let posef = helpers::transform_to_posef(&transform);
            try_update_color_scale_bias(xr, &mut self.data.color_bias_khr, state.alpha);

            for sub_image in sub_images {
                let mut quad = xr::CompositionLayerQuad::new()
                    .layer_flags(flags)
                    .pose(posef)
                    .sub_image(sub_image.0)
                    .eye_visibility(sub_image.1)
                    .space(&xr.stage)
                    .size(xr::Extent2Df {
                        width: scale_x,
                        height: scale_y,
                    });

                if let Some(color_bias_khr) = self.data.color_bias_khr.as_mut() {
                    unsafe {
                        let raw = next_chain_insert!(quad, color_bias_khr);
                        quad = xr::CompositionLayerQuad::from_raw(raw);
                    }
                }

                layers.push(CompositionLayer::Quad(quad));
            }
        }
        Ok(layers)
    }

    pub(super) fn after_input(&mut self, app: &mut AppState) -> anyhow::Result<()> {
        let want_visible = self
            .config
            .active_state
            .as_ref()
            .is_some_and(|x| x.alpha > 0.05);

        if self.data.last_visible != want_visible {
            if want_visible {
                self.config.backend.resume(app)?;
            } else {
                self.config.backend.pause(app)?;
            }
        }
        self.data.last_visible = want_visible;
        Ok(())
    }
}

fn try_update_color_scale_bias(
    xr_state: &XrState,
    color_bias_khr: &mut Option<Box<xr::sys::CompositionLayerColorScaleBiasKHR>>,
    alpha: f32,
) {
    if let Some(item) = color_bias_khr.as_mut() {
        item.color_scale.a = alpha;
        return;
    }

    if xr_state
        .instance
        .exts()
        .khr_composition_layer_color_scale_bias
        .is_none()
    {
        return;
    }
    let new_item = Box::new(xr::sys::CompositionLayerColorScaleBiasKHR {
        ty: xr::StructureType::COMPOSITION_LAYER_COLOR_SCALE_BIAS_KHR,
        next: std::ptr::null(),
        color_bias: Default::default(),
        color_scale: xr::Color4f {
            r: 1.0,
            g: 1.0,
            b: 1.0,
            a: alpha,
        },
    });
    *color_bias_khr = Some(new_item);
}
