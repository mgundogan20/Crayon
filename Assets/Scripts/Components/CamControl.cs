using UnityEngine;
using UnityEngine.InputSystem;

// Fly camera for Play mode (the demo puts it on RTcam). Moving the camera restarts FakePGA's
// render and sends the new view to the FPGA board (the RTL simulation re-renders only on R).
//   Right mouse button held + move the mouse: look around
//   W A S D: move, Q / E: down / up, Shift: faster, mouse wheel: change speed
// It reads the camera's rotation when a drag starts instead of keeping its own copy, so scene
// presets and the demo's camera reset are never overridden.
public class CamControl : MonoBehaviour
{
    [Tooltip("Degrees of rotation per pixel of mouse movement")]
    public float sensitivity = 0.15f;
    [Tooltip("Units per second")]
    public float speed = 2f;
    [Tooltip("Speed multiplier while Shift is held")]
    public float sprintMultiplier = 4f;

    float yaw, pitch;

    void Update()
    {
        var mouse = Mouse.current;
        var keyboard = Keyboard.current;
        if (mouse == null || keyboard == null) return;

        if (mouse.rightButton.wasPressedThisFrame)
        {
            Vector3 e = transform.eulerAngles;
            yaw = e.y;
            pitch = e.x > 180f ? e.x - 360f : e.x;
        }
        if (mouse.rightButton.isPressed)
        {
            Vector2 delta = mouse.delta.ReadValue();
            if (delta != Vector2.zero)
            {
                yaw += delta.x * sensitivity;
                pitch = Mathf.Clamp(pitch - delta.y * sensitivity, -89f, 89f);
                transform.rotation = Quaternion.Euler(pitch, yaw, 0f);
            }
        }

        float scroll = mouse.scroll.ReadValue().y;
        if (scroll != 0f) speed = Mathf.Clamp(speed * (scroll > 0 ? 1.2f : 1f / 1.2f), 0.05f, 50f);

        Vector3 move = Vector3.zero;
        if (keyboard.wKey.isPressed) move += transform.forward;
        if (keyboard.sKey.isPressed) move -= transform.forward;
        if (keyboard.dKey.isPressed) move += transform.right;
        if (keyboard.aKey.isPressed) move -= transform.right;
        if (keyboard.eKey.isPressed) move += Vector3.up;
        if (keyboard.qKey.isPressed) move -= Vector3.up;
        if (move != Vector3.zero)
        {
            float s = speed * (keyboard.leftShiftKey.isPressed ? sprintMultiplier : 1f);
            transform.position += move.normalized * s * Time.deltaTime;
        }
    }
}
